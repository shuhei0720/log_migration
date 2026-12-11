# App Serviceのあり・なしで分けて実行時間を見積もる

[estimate_inventory_appservice.ps1](estimate_inventory_appservice.ps1)は、[estimate_inventory.ps1](ESTIMATE.md)と同じ調査を行い、サブスクリプションをApp Serviceのあり・なしに分けて集計します。元のツールと同じく、AzureへはGETだけを送ります。先頭の設定（管理グループ・移行元ワークスペース・旧DCR）も元のツールと同じ値です。

## 1. 環境ごとに実行する

元のツールと同じアカウントでログインし、リポジトリのルートからPowerShell 7で実行します。

```powershell
az login
pwsh.exe -NoProfile -File .\tools\estimate_inventory_appservice.ps1 -Environment dev
pwsh.exe -NoProfile -File .\tools\estimate_inventory_appservice.ps1 -Environment stg
pwsh.exe -NoProfile -File .\tools\estimate_inventory_appservice.ps1 -Environment prod
```

## 2. 表示された数字を送る

最後に、環境ごとに12行が表示されます。「この環境の調査秒数」以外の行は、全体・App Serviceなし・App Serviceありの順に、3つの数字を「/」で区切って表示します。この表示を環境ごとに送ってください。

- App Serviceありは、App Service上のアプリ（種類が`Microsoft.Web/sites`のリソース）が1つ以上あるサブスクリプションです。Webアプリ・関数アプリ・Logic Apps（Standard）を含みます。アプリのないApp Serviceプランだけのサブスクリプションは、なしに入ります。
- 元のツールの11行に、「App Serviceのアプリ数」の行を加えています。ほかの行の意味は[ESTIMATE.md](ESTIMATE.md)の3と同じです。
- サブスクリプションごとの内訳は`migration/generated/estimate-appservice-<環境>.csv`に出力し、`AppServiceApps`列にアプリの数を出します。元のツールのCSVは上書きしません。

## 3. 見積りの計算

[ESTIMATE.md](ESTIMATE.md)の4の式に、App Serviceなし・ありそれぞれの数字を入れます。調査の補正には、「この環境の調査秒数」を「診断設定を調べる件数」の全体の数で割った値を使います。なし・ありでCSVを分けて実行する場合は、待機90分をそれぞれに加えます。
