# 管理グループから移行用CSVを作る

[create_targets.ps1](create_targets.ps1)は、指定した環境の管理グループ配下を調べ、その環境の移行用CSVを作ります。AzureへはGETだけを送り、リソースや設定は変更しません。

## 実行する

会社のAzureへログインし、リポジトリのルートからPowerShell 7で実行します。`-Environment`に開発は`dev`、検証は`stg`、本番は`prod`を指定します。次は開発の例です。

```powershell
az login
pwsh.exe -NoProfile -File .\tools\targets\create_targets.ps1 -Environment dev
```

`migration/generated/`に、指定した環境のファイルだけを作ります。App ServiceのWebアプリがあるサブスクリプションは`targets-<環境>-appservice.csv`、ないものは`targets-<環境>.csv`へ分けます。関数アプリとロジックアプリ（kindに`functionapp`を含む）はWebアプリとして数えません。ほかの環境のリソースグループは調べず、そのCSVも変更しません。このフォルダはGitへ登録しません。

|`-Environment`|出力ファイル（Webアプリなし／あり）|管理グループIDの末尾|名前に使う環境名|
|---|---|---|---|
|`dev`|`targets-dev.csv`／`targets-dev-appservice.csv`|`sandbox`|`dev`|
|`stg`|`targets-stg.csv`／`targets-stg-appservice.csv`|`staging`|`stg`|
|`prod`|`targets-prod.csv`／`targets-prod-appservice.csv`|`producrion`|`prod`|

管理グループのIDは、ご提示の値を設定しています。`producrion`の綴りも変更していません。開発の名前には`dev`を使い、管理グループIDの`sandbox`とは区別します。

## 略称を取り出して名前を作る

子管理グループの配下も含めてサブスクリプションを取得し、Azureで現在の状態が`Enabled`のものだけを対象にします。無効なサブスクリプションのリソースグループは調べず、CSVにも出しません。たとえば`rg-pay-prod-alert-01`があれば、略称は`pay`です。

|CSV列|生成する値|
|---|---|
|`SubscriptionName`|サブスクリプションID。表示名が重複しても識別できるようにする|
|`ResourceGroup`|`rg-pay-prod-monitor-01`|
|`StorageAccount`|`stpayprodarchjpe01`|
|`WorkspaceName`|`log-pay-prod-archive-01`|
|`LogDestination`|`Storage`|
|`VmLogDestination`|`Log`|

探すグループ名の末尾は`-<環境名>-alert-01`です。開発では`-dev-alert-01`と`-sand-alert-01`の両方を探し、どちらから取得しても、出力するRG・ストレージ・Log Analytics名には`dev`を使います。略称の英字は、ストレージ名だけ小文字にし、RG・Log Analytics名では大文字・小文字を変えずに使います。送信先を変える場合は、先頭の`$logDestination`・`$vmLogDestination`、または生成後のCSVを編集します。

次の行は、警告とCSVを確認してください。

- 略称が見つからない、または異なる略称が複数ある：略称を`<サービス略称>`にします。開発で同じ略称のdev・sand両方のグループがある場合は、1候補として扱います。大文字・小文字だけ違う略称は、異なる略称として扱います。
- 生成したストレージ名が24文字を超える、記号が入る、`jpe`が2か所以上ある：略称を省略せず、その名前をCSVへ出して警告します。移行前に修正が必要です。
- 配下に有効なサブスクリプションがない：見出しだけのCSVを2つ作ります。Webアプリあり・なしの一方が0件の場合も、そのCSVは見出しだけです。

一覧の取得に失敗した場合は、CSVを出力せずに停止します。選択した環境の有効なサブスクリプションを調べ終わってから書き出すため、取得失敗で前回のCSVを上書きしません。正常に取得できた場合は、その環境のファイルだけを作成・上書きします。

内容を確認し、作業する環境・群のCSVだけを`targets.csv`へコピーします。2つのCSVは同じ6列のため、どちらも移行スクリプトへそのまま渡せます。本番のWebアプリなしの例です。

```powershell
Copy-Item .\migration\generated\targets-prod.csv .\migration\targets.csv
```

続いて`common.ps1`の環境・移行元を指定し、[移行手順](../../migration/README.md)に沿って事前確認します。保存先名が使用済みかどうかは、移行側の事前確認で調べます。このCSV作成スクリプトは、移行処理を開始しません。

## サブスクリプション名のCSVを作る

[convert_subscription_names.ps1](convert_subscription_names.ps1)は、`migration/generated/`にある、名前の先頭が`target`のCSVを環境に関係なくすべて読み、`SubscriptionName`列のIDをサブスクリプション名に置き換えたCSVを作ります。create_targets.ps1が作ったCSVに加え、手で分けたCSV（`targets-dev-lock.csv`など）も対象です。名前は、移行スクリプトと同じく`az login`で取得済みの一覧（`az account list --all`）から引きます。元のCSVとほかの列は変更しません。

```powershell
pwsh.exe -NoProfile -File .\tools\targets\convert_subscription_names.ps1
```

|読み取るCSV|作るCSV|
|---|---|
|`targets-dev.csv`|`targets-dev-names.csv`|
|`targets-prod-appservice.csv`|`targets-prod-appservice-names.csv`|
|`targets-dev-lock.csv`など、先頭が`target`のCSV|元の名前に`-names`を付けたCSV|

`-names.csv`で終わるCSVは、作ったCSVのため読みません。先頭が`target`でないCSV（`locks_dev.csv`など、ほかのツールの結果）も読みません。

- 対象のCSVが1つもない、または`SubscriptionName`列がないCSVがある場合は、何も書き出さずに停止します。
- 一覧にないIDがある場合も、何も書き出さずに停止します。対象のテナントへ`az login`し直してください。ログイン後に作成・名前変更したサブスクリプションも、ログインし直すと反映されます。
- 同じ名前のサブスクリプションが複数ある場合は警告します。移行スクリプトは名前から1つに決められないため、その名前のCSVは`targets.csv`に使えません。IDのCSVを使ってください。

## 通知用の一覧を作る

[make_notice_list.ps1](make_notice_list.ps1)は、convert_subscription_names.ps1が作った`-names.csv`を読み、日程・サブスクリプション名・リソースグループ・ストレージ・ログアナの5列の一覧（`notice-list.csv`）を1つ作ります。Excelで開いてすべてコピーし、[全体通知の文面](NOTICE_SCHEDULE.md)の「＜貼り付け＞」へ貼ります。Azureへは接続しません。

```powershell
pwsh.exe -NoProfile -File .\tools\targets\make_notice_list.ps1
```

`-names.csv`は`migration/generated/names/`から読みます。別のフォルダに置いた場合は、`-Directory`にそのフォルダを指定します。日程とCSVの割り当ては、スクリプトの先頭の`$schedule`に書いています。本番のWebアプリなしは、手で2つに分けた`targets-prod1-names.csv`・`targets-prod2-names.csv`を、それぞれ1回目・2回目にします。

次の場合は、一覧を書き出さずに停止します。

- 割り当てたCSVがない、または`SubscriptionName`・`ResourceGroup`・`StorageAccount`・`WorkspaceName`列がない。
- 割り当てていない`-names.csv`（分ける前の`targets-prod-names.csv`など）に行がある。通知から漏れるか、重なるためです。見出しだけなら続けます。
- 同じサブスクリプションが2つの日程にある。

## 移行先へ設定する値

ストレージの地域・保持期間・アクセス制御と、Log Analyticsの設定値は、[移行スクリプトの使い方](../../migration/README.md#step1元の設定を残し新しい送信設定を作る)を参照してください。CSV作成スクリプトは名前と送信先の指定を作り、Azureの設定は変更しません。
