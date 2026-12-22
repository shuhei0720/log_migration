# 移行対象リソースの独自の診断設定を調べる

[inspect_custom_diagnostics.ps1](inspect_custom_diagnostics.ps1)は、指定した1つのサブスクリプションで、移行対象のリソースに独自の診断設定がどれだけあるかを調べます。AzureへはGETだけを送り、リソースや設定は変更しません。

## 実行する

移行元のLog Analytics（`$targetWorkspaceId`）と新しい診断設定の名前（`$newDiagnosticSettingName`）は、`migration/common.ps1`から読みます。調べる環境の値になっていることを確認してから、リポジトリのルートでPowerShell 7から実行します。`-Subscription`には、サブスクリプションのIDまたは名前を指定します。

```powershell
az login
pwsh.exe -NoProfile -File .\tools\survey\inspect_custom_diagnostics.ps1 -Subscription <IDまたは名前>
```

## 数え方

|用語|内容|
|---|---|
|移行対象のリソース|移行元のLog Analyticsへ送る診断設定（旧設定）があるリソース。移行と同じく、ストレージの子サービス（Blob・File・Queue・Table）とRedis Enterpriseの子データベースも1件ずつ数える。VM・VMSSのDCR関連付けは含めない|
|独自の診断設定|移行対象のリソースにある、旧設定と、名前が`$newDiagnosticSettingName`の診断設定（移行で作る新しい設定）以外の診断設定。旧設定がほかの送り先にも送っていても、独自には数えない|

## 出力

画面に次の件数と割合を表示します。割合の分母は、移行対象のリソースの数です。

- 独自の診断設定があるリソース
- そのうち、送り先の種類（Log Analytics・ストレージ・Event Hub・パートナー）ごとのリソース。1つのリソースが複数の種類へ送っていれば、それぞれに数えるため、合計は独自の診断設定があるリソースの数を超えることがあります。

独自の診断設定がないリソースの一覧は、`migration/generated/no_custom_diagnostics_<サブスクリプションID>.csv`に書き出します。

診断設定を読めなかったリソースは警告し、件数と割合には含めません。リソース一覧を読めない場合やサブスクリプションを1つに決められない場合は、CSVを書き出さずに止まります。
