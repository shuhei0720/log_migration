# 診断設定の変更によるApp Serviceの再起動（検証結果）

2026-12-10

## 結論

- 移行（step1\_copy.ps1・step3\_delete.ps1・rollback.ps1）では、App Serviceは再起動しません。
- ただし、`LogDestination`が`None`・空欄の行（削除だけ）は、新設定を作らずに旧設定を削除します。送るログの種類が変わるため、step3と切り戻しで再起動することがあります。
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

検証用のWebアプリ（WindowsとLinuxを1つずつ）を作り、診断設定を操作する前後で再起動したかを確かめます。PowerShell 7で`az login`を済ませ、`az account set --subscription <サブスクリプションID>`で検証に使うサブスクリプションを選んでから実行します。

1. 検証用のWebアプリを作ります。`$suffix`は、アプリ名が世界で一意になるよう英小文字・数字にします。ランタイムが使えない場合は、`az webapp list-runtimes`で表示される値に置き換えます。

   ```powershell
   $rg = 'rg-restart-check'; $location = 'japaneast'; $suffix = '<英小文字・数字>'
   $win = "app-restart-win-$suffix"; $lnx = "app-restart-lnx-$suffix"
   az group create -n $rg -l $location -o none
   # Azure CLI 2.88以降は既定がLinuxのため、Windowsのプランには --is-linux false を付ける（2.87以前は付けない）
   $windows = if ([version](az version | ConvertFrom-Json).'azure-cli' -ge [version]'2.88') { '--is-linux', 'false' }
   az appservice plan create -g $rg -n asp-restart-win -l $location --sku B1 @windows -o none
   az appservice plan create -g $rg -n asp-restart-lnx -l $location --sku B1 --is-linux -o none
   az webapp create -g $rg -p asp-restart-win -n $win --runtime 'dotnet:10' -o none
   az webapp create -g $rg -p asp-restart-lnx -n $lnx --runtime 'PYTHON:3.12' -o none
   # 待っている間にアプリが止まらないよう、常時接続を有効にする
   foreach ($app in $win, $lnx) { az webapp config set -g $rg -n $app --always-on true -o none }
   ```

2. 再起動を確かめる`Show-Start`を用意します。両アプリの起動時刻を、日本時間で古い順に表示します。Linuxはコンテナーのログに残っている起動の記録を、Windowsは`Show-Start`で確認した起動時刻を表示します。Windowsの記録は、PowerShellを閉じると消えます。

   ```powershell
   $sites = "https://management.azure.com$(az group show -n $rg --query id -o tsv)/providers/Microsoft.Web/sites"
   $starts = @{ Windows = @(); Linux = @() }
   function ConvertTo-Jst($time) { ([datetime]$time).ToUniversalTime().AddHours(9).ToString('yyyy/MM/dd HH:mm:ss') }
   function Show-Start {
       $before = @{ Windows = $starts.Windows[-1]; Linux = $starts.Linux[-1] }
       $list = az rest --method get --url "$sites/$win/processes?api-version=2023-12-01" 2>$null | ConvertFrom-Json
       foreach ($p in $list.value | Where-Object { $_.properties.name -eq 'w3wp' }) {
           $d = (az rest --method get --url "$sites/$win/processes/$($p.properties.id)?api-version=2023-12-01" 2>$null | ConvertFrom-Json).properties
           if ($d -and -not $d.is_scm_site) { $starts.Windows = @($starts.Windows + (ConvertTo-Jst $d.start_time) | Sort-Object -Unique) }
       }
       $log = @(az rest --method post --url "$sites/$lnx/containerlogs?api-version=2023-12-01" 2>$null |
           Select-String "^(\S+) Starting container: \S+_$lnx\." | ForEach-Object { ConvertTo-Jst $_.Matches[0].Groups[1].Value })
       $starts.Linux = @($starts.Linux + $log | Sort-Object -Unique)
       "確認時刻: $(ConvertTo-Jst (Get-Date))（日本時間）"
       foreach ($os in 'Windows', 'Linux') {
           $result = if (-not $starts[$os]) { 'まだ取得できません' }
                     elseif (-not $before[$os]) { '初回の確認' }
                     elseif ($starts[$os][-1] -ne $before[$os]) { '前回の確認から再起動あり' }
                     else { '前回の確認から再起動なし' }
           "`n${os}: $result"
           $starts[$os] | ForEach-Object { "  起動 $_" }
       }
   }
   ```

3. `Show-Start`を実行します。アプリを作った直後は「まだ取得できません」と表示されます。両方に起動時刻が表示されるまで、数分おきに実行します。
4. 診断設定を操作し、5分待ってから`Show-Start`を実行します。「前回の確認から再起動あり」と表示されたアプリは、再起動しています。
5. 確認が終わったら、検証用のリソースを削除します。

   ```powershell
   az group delete -n $rg --yes
   ```
