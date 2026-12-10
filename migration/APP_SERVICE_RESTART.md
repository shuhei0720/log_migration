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

検証用のWebアプリを作り、診断設定を操作する前後で再起動したかを確かめます。PowerShell 7で`az login`を済ませ、`az account set --subscription <サブスクリプションID>`で検証に使うサブスクリプションを選んでから実行します。

1. 検証用のWebアプリを作ります。`$name`は世界で一意な名前にします。

   ```powershell
   $rg = 'rg-restart-check'; $location = 'japaneast'; $name = 'app-restart-check-<任意の英数字>'
   az group create -n $rg -l $location -o none
   ```

   続けて、WindowsかLinuxのどちらか一方だけを実行します。Azure CLIが2.94より古く`--is-linux false`でエラーになる場合は、`false`を含めて外します。ランタイムが使えない場合は、`az webapp list-runtimes`で表示される値に置き換えます。

   Windowsの場合：

   ```powershell
   az appservice plan create -g $rg -n asp-restart-check -l $location --sku B1 --is-linux false -o none
   az webapp create -g $rg -p asp-restart-check -n $name --runtime 'dotnet:10' -o none
   ```

   Linuxの場合：

   ```powershell
   az appservice plan create -g $rg -n asp-restart-check -l $location --sku B1 --is-linux -o none
   az webapp create -g $rg -p asp-restart-check -n $name --runtime 'PYTHON:3.12' -o none
   ```

   最後に、待っている間にアプリが止まらないよう、常時接続を有効にします。

   ```powershell
   az webapp config set -g $rg -n $name --always-on true -o none
   ```

2. 再起動を確かめる`Show-Start`を用意します。Windowsではアプリのプロセス（w3wp）の起動時刻を、Linuxではコンテナーの起動時刻（最新3件）を表示します。

   ```powershell
   $id = az webapp show -g $rg -n $name --query id -o tsv
   $linux = (az webapp show -g $rg -n $name --query reserved -o tsv) -eq 'true'
   function Show-Start {
       if ($linux) {
           az rest --method post --url "https://management.azure.com$id/containerlogs?api-version=2023-12-01" 2>$null |
               Select-String 'Starting container' | ForEach-Object Line | Sort-Object | Select-Object -Last 3
       }
       else {
           foreach ($p in az rest --method get --url "https://management.azure.com$id/processes?api-version=2023-12-01" --query "value[?properties.name=='w3wp'].properties.id" -o tsv) {
               az rest --method get --url "https://management.azure.com$id/processes/${p}?api-version=2023-12-01" --query "{id:properties.id, start:properties.start_time, scm:properties.is_scm_site}" -o tsv
           }
       }
   }
   ```

3. 診断設定を操作する前に`Show-Start`を実行し、結果を控えます。作成直後は何も表示されないか、エラーになることがあります。その場合は数分待って再実行します。
4. 診断設定を操作し、5分待ってから`Show-Start`を実行します。Windowsでは3列目が`True`の行（Kudu用）を除いた起動時刻を、Linuxでは最新の行の時刻を、手順3と比べます。変わっていれば再起動しています。
5. 確認が終わったら、検証用のリソースを削除します。

   ```powershell
   az group delete -n $rg --yes
   ```
