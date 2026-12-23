# 移行スクリプトが扱えない旧診断設定を調べる

[inspect_migration_risks.ps1](inspect_migration_risks.ps1)は、`migration/targets.csv`の各サブスクリプションに、移行スクリプトが取りこぼす・止まる・ほかの送信まで止める旧診断設定がないか調べます。AzureへはGETだけを送り、リソースや設定は変更しません。

## 実行する

環境、移行元のLog Analytics（`$targetWorkspaceId`）と対象の一覧は、`migration/common.ps1`と`migration/targets.csv`から読みます。調べる環境の値になっていることを確認してから、リポジトリのルートでPowerShell 7から実行します。

```powershell
az login
pwsh.exe -NoProfile -File .\tools\survey\inspect_migration_risks.ps1
```

## 調べる内容

旧診断設定は、移行元のLog Analyticsへ送る診断設定です。

|Check|該当する旧診断設定|移行への影響|
|---|---|---|
|取りこぼし|FileStorageのBlob・Queue・Table、BlockBlobStorage・BlobStorageのFile・Queue・Tableにある|移行スクリプトと利用者向けの削除ツールが調べないため、移行も削除もされずに残る|
|保存先を作れない地域|Defender for Storageの設定を扱えない地域のリソースにある（CSVにストレージ名がある行だけ調べる）|step1が、その地域のストレージを作ったあとで止まる|
|保持期間|ログまたはメトリックの保持期間が有効で、1日以上|step1で新しい診断設定を作成できない|
|ほかの送信先|ストレージ・Event Hub・Service Bus・パートナーへも送っている|step3で旧診断設定を削除すると、その送信も止まる|
|調査失敗|診断設定を読めなかったリソース、または調べられなかったサブスクリプション|－|

## 出力

画面に、サブスクリプションごとの件数を表示します。該当した旧診断設定の一覧は、`migration/generated/migration_risks_<環境>.csv`に書き出します。該当がなければ、見出しだけのCSVになります。

|列|内容|
|---|---|
|SubscriptionId、SubscriptionName|サブスクリプションのIDと、CSVに書いた名前|
|Check|上の表の種類|
|ResourceId|旧診断設定があるリソース|
|SettingName|旧診断設定の名前|
|Detail|該当した理由|

調べられなかったサブスクリプションがあっても、残りのサブスクリプションを調べてからエラーで終わります。
