# 診断設定の変更によるApp Serviceの再起動（検証結果）

2026-12-10

## 結論

- 移行（step1\_copy.ps1・step3\_delete.ps1・rollback.ps1）では、App Serviceは再起動しません。
- App Serviceは、アプリから送るログの種類が変わると再起動します。診断設定の追加・更新・削除のどれでも起こります。
- 送るログの種類が変わらない操作（同じ内容の設定の追加・削除、送信先だけの変更、メトリックだけの設定の追加・削除）では再起動しません。
- 移行は、旧設定と同じ内容の新設定を作ってから旧設定を削除します。切り戻しは、旧設定を戻してから新設定を削除します。どちらも送るログの種類は変わりません。

## 公式ドキュメントの記載

[診断ログの有効化](https://learn.microsoft.com/ja-jp/azure/app-service/troubleshoot-diagnostic-logs)の「ログを Azure Monitor に送信する」に、次のように書かれています。

> 診断設定を追加すると、App Service がアプリ設定をアプリに追加し、それによってアプリの再起動がトリガーされます。

更新・削除については書かれていません。[Microsoft Q&A](https://learn.microsoft.com/en-us/answers/questions/5973602/update-change-azure-linux-web-app-diagnostic-setti)には、既存の設定からログの種類を外して再起動した事例があります。

## 検証結果

| 操作 | 送るログの種類 | 再起動した回数 |
| --- | --- | --- |
| 1件目の追加、最後の削除 | 変わる | 112/112 |
| メトリックだけの設定がある状態で、ログを送る設定を追加・削除 | 変わる | 42/42 |
| 既存の設定でログの種類を外す・戻す | 変わる | 57/63（※） |
| 既存の設定にない種類を送る2件目の追加・削除 | 変わる | 30/42（※） |
| 同じ内容の2件目の追加（step1・切り戻し）、2件のうち1件の削除（step3・切り戻し） | 変わらない | 0/70 |
| 送信先だけの変更 | 変わらない | 0/21 |
| メトリックだけの設定の追加・削除 | 変わらない | 0/126 |

※ WindowsのWebアプリは、監査ログ（AppServiceAuditLogs）の増減では再起動しませんでした。コンソールログ（Functionsは関数ログ）の増減では、すべてのアプリが再起動しました。

再起動したときの影響です。

| アプリの種類 | 再起動が始まるまで | アクセスへの影響 |
| --- | --- | --- |
| Windows（ASP.NET） | 7〜22秒 | なし |
| Windows（ASP.NET、App Serviceログ有効） | 7〜17秒 | なし |
| Windows Functions（Node） | 6〜18秒 | 37回中22回でアクセスが失敗。うち11回は16〜35秒アクセスできない |
| Linux（Python） | 20〜57秒 | 37回中1回、105秒アクセスできない |
| Linux（Python、App Serviceログ有効） | 27〜66秒 | 37回中1回、60秒アクセスできない |
| Linux（カスタムコンテナー） | 17〜96秒 | なし（応答が最大13秒遅れた） |
| Linux Functions（Python） | 20〜67秒 | なし（応答が最大13秒遅れた） |

- WindowsのWebアプリは、新しいプロセスを起動してから入れ替えるため、アクセスは止まりませんでした。
- Linuxは、新しいコンテナーが起動確認に通ってから切り替わります。起動確認が時間切れ（約230秒）になったときだけ、元のコンテナーも止まりアクセスできなくなりました。

## 検証方法

- 2026-12-09〜10に、7種類のアプリで行いました。プランはすべてB1・1台構成です。「App Serviceログ有効」は、App Serviceログ（アプリケーションログ・Webサーバーログなど）を有効にしたアプリです。
- Log Analyticsへ送る診断設定を5分間隔で変更し、同じ地域のコンテナーから各アプリへ1秒ごとにアクセスしました。キャッシュの影響を避けるため、アクセスのたびにURLを変えてno-cacheを付け、アプリは自分のプロセスの起動時刻を返すようにしました。
- 再起動はAzure側の記録でも確かめました。Windowsはプロセスの起動時刻、Linuxはコンテナーのログです。
- 複数台構成と、B1より上のプランは検証していません。

## 自環境での確認手順

検証用のWebアプリを作り、移行と同じ操作で再起動しないことを確かめます。所要時間は約30分です。PowerShell 7で`az login`を済ませ、`az account set --subscription <サブスクリプションID>`で検証に使うサブスクリプションを選んでから実行します。

1. 検証用のWebアプリと、ログの送信先2つを作ります。`$name`は世界で一意な名前にします。Linuxで試す場合は、`# Windows`の2行の代わりに`# Linux`の2行を実行します。Azure CLIが2.94より古く`--is-linux false`でエラーになる場合は、`false`を含めて外します。ランタイムが使えない場合は、`az webapp list-runtimes`で表示される値に置き換えます。

   ```powershell
   $rg = 'rg-restart-check'; $location = 'japaneast'; $name = 'app-restart-check-<任意の英数字>'
   az group create -n $rg -l $location -o none
   az monitor log-analytics workspace create -g $rg -n law-check-old -l $location -o none
   az monitor log-analytics workspace create -g $rg -n law-check-new -l $location -o none
   # Windows
   az appservice plan create -g $rg -n asp-restart-check -l $location --sku B1 --is-linux false -o none
   az webapp create -g $rg -p asp-restart-check -n $name --runtime 'dotnet:10' -o none
   # Linux
   az appservice plan create -g $rg -n asp-restart-check -l $location --sku B1 --is-linux -o none
   az webapp create -g $rg -p asp-restart-check -n $name --runtime 'PYTHON:3.12' -o none
   # 待っている間にアプリが止まらないよう、常時接続を有効にする
   az webapp config set -g $rg -n $name --always-on true -o none
   ```

2. 診断設定を作る`Set-Diag`と、再起動を確かめる`Show-Start`を用意します。`Show-Start`は、Windowsではアプリのプロセス（w3wp）の起動時刻を、Linuxではコンテナーの起動時刻（最新3件）を表示します。

   ```powershell
   $id = az webapp show -g $rg -n $name --query id -o tsv
   $linux = (az webapp show -g $rg -n $name --query reserved -o tsv) -eq 'true'
   function Set-Diag($setting, $workspace) {
       $workspaceId = az monitor log-analytics workspace show -g $rg -n $workspace --query id -o tsv
       @{ properties = @{ workspaceId = $workspaceId
               logs = @(@{ categoryGroup = 'allLogs'; enabled = $true })
               metrics = @(@{ category = 'AllMetrics'; enabled = $true }) } } |
           ConvertTo-Json -Depth 5 | Set-Content diag.json
       az rest --method put --url "https://management.azure.com$id/providers/Microsoft.Insights/diagnosticSettings/${setting}?api-version=2021-05-01-preview" --body '@diag.json' -o none
   }
   function Show-Start {
       if ($linux) {
           az rest --method post --url "https://management.azure.com$id/containerlogs?api-version=2023-12-01" 2>$null |
               Select-String 'Starting container' | ForEach-Object Line | Sort-Object | Select-Object -Last 3
       }
       else {
           foreach ($p in az rest --method get --url "https://management.azure.com$id/processes?api-version=2023-12-01" --query "value[?properties.name=='w3wp'].properties.id" -o tsv) {
               az rest --method get --url "https://management.azure.com$id/processes/${p}?api-version=2023-12-01" --query "[properties.id, properties.start_time, properties.is_scm_site]" -o tsv
           }
       }
   }
   ```

3. `Show-Start`を実行し、結果を控えます。
4. `Set-Diag old-setting law-check-old`で、移行前からある設定（旧設定）を作ります。この操作では再起動します。5分待って`Show-Start`を実行し、結果が変わることを確かめます。
5. `Set-Diag new-setting law-check-new`で、同じ内容の設定を別の送信先へ作ります（step1と同じ操作）。5分待って`Show-Start`を実行し、手順4から変わらないことを確かめます。
6. 次のコマンドで旧設定を削除します（step3と同じ操作）。5分待って`Show-Start`を実行し、変わらないことを確かめます。

   ```powershell
   az rest --method delete --url "https://management.azure.com$id/providers/Microsoft.Insights/diagnosticSettings/old-setting?api-version=2021-05-01-preview"
   ```

7. 検証用のリソースを削除します。

   ```powershell
   az group delete -n $rg --yes
   ```

結果は、Windowsでは3列目が`true`の行（Kudu用）を除いた起動時刻を、Linuxでは最新の行の時刻を比べます。変わらなければ再起動していません。会社のポリシーで診断設定が自動で付く場合は、すでにログを送る設定があるため、手順4で再起動しないことがあります。手順5・6の確かめ方は同じです。
