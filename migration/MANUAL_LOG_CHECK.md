# Azure portalで移行先にログが届いたことを確認する

step2の完了後、step3で旧設定を削除する前に使います。App ServiceとBlobはストレージ・Log Analyticsの両方で、VMはLog Analyticsで確認します。各送信先で対象リソースのログを1件見つければ合格です。

テスト環境の検証では、新しい診断設定を作ってから60分より前の操作は、ストレージに届かないことがありました。60分以降の操作は、すべて届きました。そのため、確認には、step1から60分以上たってから行った操作を使います。

## 1. 確認するリソースを選び、ログを発生させる

1. 送信元の［診断設定］で、新しい設定の送信先を確認します。App Serviceは `AppServiceHTTPLogs`、ストレージアカウントの **Blobサービス** は `StorageRead` または `StorageWrite` を送るものを選びます。送信先がサブスクリプションごとに異なる場合は、ストレージ宛てとLog Analytics宛てからそれぞれ1例ずつ選びます。
2. **App Service** は対象のWebアプリのページをブラウザーで開きます。アクセスした時刻とURLのパス（例：`/health`）を控えます。
3. **Blob** は**送信元**のコンテナーに、日時を付けた小さいファイル（例：`log-check-1204-1530.txt`）をアップロードし、そのファイルをダウンロードします。ファイル名と操作時刻を控えます。
4. **VM** は新しいDCRを関連付けたVMを選びます。新設定を作成した後のWindowsイベントまたはSyslogを使うため、VMへのログインは不要です。VMとWebアプリのリソースIDは、それぞれの［プロパティ］からコピーできます。

## 2. 保存先ストレージでApp ServiceとBlobを確認する

Azure portalで、手順1の**保存先**ストレージアカウント →［データ ストレージ］→［コンテナー］を開きます。公開ネットワークが無効なアカウントはプライベート接続を利用できる端末から開き、Blobの読み取り権限を持つMicrosoft Entraアカウントで参照します。

|送信元|開くコンテナー|探すログ|
|---|---|---|
|App Service|`insights-logs-appservicehttplogs`|対象のWebアプリ名のフォルダーで、`properties.CsUriStem` が開いたページのパスと一致するログ。HTTPステータスは `properties.ScStatus` で確認（例：`200`）|
|Blob|`insights-logs-storageread`（ダウンロード）または `insights-logs-storagewrite`（アップロード）|送信元ストレージの `blobServices/default` のフォルダーで、`properties.objectKey` に手順1のファイル名を含む読み取りまたは書き込み|

各コンテナーで `resourceId=` から送信元をたどり、該当する年月日・時刻の `PT1H.json` を開きます。時刻フォルダーはUTCです。日本時間15時30分の操作なら同日の `h=06` を探します。正時の直前に操作した場合は、次の時間のフォルダーも確認します。JSONを表示またはダウンロードし、表のパスやファイル名で検索します。

## 3. 保存先Log AnalyticsでApp Service・Blob・VMを確認する

手順1の**保存先**ワークスペース →［ログ］を開き、KQLモードを選びます。時間の範囲をApp Service・Blobは手順1の操作時刻から現在まで、VMは新設定を作成した時刻から現在までに設定します。以下は1つずつ実行してください。

**App Service** — リソースIDとパスを実際の値に置き換えます。ログの記録時刻はアクセスした時刻とずれることがあります。操作した時間帯の結果から、開いたページのパスとHTTPステータス（例：`GET` でページを取得した場合は `200`）を確認します。

```kusto
AppServiceHTTPLogs
| where _ResourceId =~ "<WebアプリのリソースID>"
| where CsUriStem == "/health"
| project TimeGenerated, CsMethod, CsUriStem, ScStatus
| order by TimeGenerated desc
```

**Blob** — アカウント名とファイル名を実際の値に置き換えます。送信元で操作したファイルのURIと操作名を確認します。

```kusto
StorageBlobLogs
| where AccountName =~ "<送信元ストレージアカウント名>"
| where Uri contains "log-check-1204-1530.txt"
| project TimeGenerated, OperationName, Uri
| order by TimeGenerated desc
```

**VM** — リソースIDを実際の値に置き換えます。Windowsは次のクエリを使い、Linuxは先頭行の `Event` を `Syslog` に変更します。新設定を作成した後の時刻で、対象VMのログが1行あれば合格です。

```kusto
Event
| where _ResourceId =~ "<VMのリソースID>"
| top 1 by TimeGenerated desc
| project TimeGenerated, Computer
```

## 4. 結果を記録する

|確認項目|合格条件|判定|
|---|---|---|
|App Service → ストレージ|対象アプリのJSONに、開いたページへのリクエストが1件ある|未確認|
|App Service → Log Analytics|操作した時間帯に、対象アプリのページのパスとHTTPステータスが一致する行が1件ある|未確認|
|Blob → ストレージ|送信元のBlobサービスのJSONに、確認用ファイルの読み書きが1件ある|未確認|
|Blob → Log Analytics|送信元アカウントのクエリに、確認用ファイルの読み書きが1件ある|未確認|
|VM → Log Analytics|対象VMの `Event` または `Syslog` に、新設定作成後のログが1件ある|未確認|

操作直後に見つからない場合は、少し待って一覧を更新するか、クエリの終了時刻を現在にして再実行します。それでも見つからなければ、手順1で控えた送信先と、検索した時間帯を照合してください。
