# 移行スクリプトが扱えない旧診断設定を調べる

[inspect_migration_risks.ps1](inspect_migration_risks.ps1)は、各環境の管理グループ配下の全サブスクリプションに、移行スクリプトが取りこぼす・止まる・ほかの送信まで止める旧診断設定がないか調べます。AzureへはGETだけを送り、リソースや設定は変更しません。

## 実行する

`migration/`にある`common_<環境名>.ps1`をすべて読み込み、ファイルごとに、その環境の移行元のLog Analytics（`$targetWorkspaceId`）と管理グループを使います。`targets.csv`は読みません。リポジトリのルートでPowerShell 7から実行します。

```powershell
az login
pwsh.exe -NoProfile -File .\tools\survey\inspect_migration_risks.ps1
```

`common_<環境名>.ps1`がほかのフォルダにある場合は、`-CommonDirectory <フォルダ>`を付けます。

対象は、管理グループ配下（子管理グループの配下も含む）で、状態がEnabledのサブスクリプションです。

## 調べる内容

旧診断設定は、移行元のLog Analyticsへ送る診断設定です。

|Check|該当する旧診断設定|移行への影響|
|---|---|---|
|取りこぼし|FileStorageのBlob・Queue・Table、BlockBlobStorage・BlobStorageのFile・Queue・Tableにある|移行スクリプトと利用者向けの削除ツールが調べないため、移行も削除もされずに残る|
|保存先を作れない地域|Defender for Storageの設定を扱えない地域のリソースにある|CSVにストレージ名があると、step1が、その地域のストレージを作ったあとで止まる|
|保持期間|ログまたはメトリックの保持期間が有効で、1日以上|step1で新しい診断設定を作成できない|
|ほかの送信先|ストレージ・Event Hub・Service Bus・パートナーへも送っている|step3で旧診断設定を削除すると、その送信も止まる|
|調査失敗|診断設定を読めなかったリソース、または調べられなかったサブスクリプション・環境|－|

## 出力

画面に、サブスクリプションごとの件数と、環境ごとの合計を表示します。該当した旧診断設定の一覧は、環境ごとに`migration/generated/migration_risks_<環境名>.csv`へ書き出します。該当がなければ、見出しだけのCSVになります。

|列|内容|
|---|---|
|SubscriptionId、SubscriptionName|サブスクリプションのIDと名前|
|Check|上の表の種類|
|ResourceId|旧診断設定があるリソース|
|SettingName|旧診断設定の名前|
|Detail|該当した理由|

調べられなかったサブスクリプションや環境があっても、残りを調べてからエラーで終わります。
