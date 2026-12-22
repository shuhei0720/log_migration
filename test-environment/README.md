# 移行テスト用のリソースを作る

VM、ストレージアカウント、App Serviceなどを2つのサブスクリプションへ作ります。作成後の移行・切り戻しは、[総合テスト手順](INTEGRATION_TEST.md)で試します。

**旧診断設定と旧DCR関連付けは、会社の既存ポリシーで付けます。** このスクリプトは旧設定を作らず、管理グループ・ポリシー・サブスクリプションの所属も変更しません。

## 1. 作成先を指定する

PowerShell 7と、Ownerとしてログイン済みのAzure CLIを使います。実行例は同梱のテスト用公開鍵 `fixture.pub` を読み込みます。このテストではVMにログインしないため、秘密鍵は保管していません。

`resource_types_fixture.ps1`先頭に指定します。

|変数|指定する内容|
|---|---|
|`$SubscriptionIds`|2つのサブスクリプションID|
|`$ExistingVnetIds`|同じ順序で、それぞれの既存VNetのリソースID|
|`$Locations`|4つの配置先地域。A-R1とB-R2は対応するVNetの地域|

1つ目のサブスクリプションに`fx-<RunId>-a`、2つ目に`fx-<RunId>-b`を作り、各リソースを指定の地域に配置します。Firewall本体・専用Public IP・Firewall Policyの3件は、2つ目の既存VNetと同じグループへ作ります。AKSなどの管理用リソースグループは別に記録します。

各VNetには次のサブネットが必要です。IPアドレスは実際のVNetから取得します。

|サブネット名|サイズ|
|---|---|
|ProtectSubnet|/27|
|PrivateSubnet|/26|
|ApplicationGatewaySubnet|/24|
|VNetIntegrationSubnet|/26|
|AzureFirewallSubnet|/26|

ASEを作る場合はA側のProtectSubnetを`Microsoft.Web/hostingEnvironments`へ、Container Appsを作る場合はA側のVNetIntegrationSubnetを`Microsoft.App/environments`へ委任しておきます。スクリプトは既存VNet・サブネットを変更せず、NSGやルートテーブルも関連付けません。

## 2. 作るリソースを選ぶ

テンプレートには56種類があります。以下の実行例は、移行の主な経路を確かめる種類だけを`Types`で選ぶプリセットです。ストレージの4子サービス、SQL master、Web・Functionsのスロット、VM・VMSSのDCR関連付けと、2つのサブスクリプション・4つの地域を含みます。選んだ種類を作るのに必要なリソースは自動で加わります。

すべての種類を作る場合は、`Types`を指定せず、`IncludeAse`も指定します。Code Signing・Bing・ExpressRouteは提供条件により、Databricks・旧Redisは`SkipTypes`の既定値により、どちらの場合も作りません。実際の作成一覧と省略理由は、Planが出す`plan.json`で確認します。

|引数|指定する内容|
|---|---|
|`Types`|作る種類。省略するとすべての種類が対象。一覧にない種類を指定すると止まる。条件付きの種類（VMなど）は`IncludeConditional`も要る|
|`SkipTypes`|指定した種類の単独リソースを省く。VM用NIC・OSディスクなどの付随リソースは作る。必要な依存先を省くと停止する|
|`IncludeConditional`|有料・配置条件のあるリソースも含める|
|`IncludeAse`|App Service Environment（ASE）を含める|
|`LoadCount`|負荷テスト用NSGの追加数。サブネットには関連付けない|
|`VmssSize`|VMSSのVMサイズ。既定は`Standard_D2s_v4`。利用できない地域・Subでは使用可能なサイズを指定する。PlanとDeployで同じ値を使う|
|`BudgetJPY`|計画予算。課金を止める上限ではない|

## 3. 計画を確認して作成する

リポジトリのルートから実行します。`RunId`は英小文字・数字8～13文字で、毎回違う値にします。

```powershell
Set-Location .\test-environment
$run = 'sample261119'
# プリセット：作る種類
$types = @(
    'microsoft.storage/storageaccounts'          # Blob・File・Queue・Tableの子サービス
    'microsoft.web/serverfarms'                  # App Serviceプラン
    'microsoft.web/sites'                        # Webアプリと関数アプリ
    'microsoft.web/sites/slots'                  # 両方のスロット
    'microsoft.sql/servers'                      # SQLサーバーとmaster
    'microsoft.sql/servers/databases'            # SQLデータベース
    'microsoft.compute/virtualmachines'          # VM 2台。旧DCRの関連付け
    'microsoft.compute/virtualmachinescalesets'  # VMSS 2つ。台数0
    'microsoft.keyvault/vaults'
    'microsoft.network/networksecuritygroups'
    'microsoft.operationalinsights/workspaces'
)
$options = @{
    RunId = $run
    BudgetJPY = 10000
    Types = $types
    IncludeConditional = $true                   # VMは条件付きの種類のため
    AdminSshPublicKey = (Get-Content -LiteralPath './fixture.pub' -Raw).Trim()
    LoadCount = 0
}
.\resource_types_fixture.ps1 -Action Plan @options
# plan.jsonを確認する。
.\resource_types_fixture.ps1 -Action Deploy @options
# 会社ポリシーによる診断設定を取得する。
.\resource_types_fixture.ps1 -Action Capture -RunId $run
```

|Action|実行すること|結果を見る場所|
|---|---|---|
|Plan|名前・ID・地域を組み立て、SQLの候補地域を試す順に表示する。Azureへは接続しない|`runs/<RunId>/plan.json`の`resources`・`skipped`・`sqlLocations`|
|Deploy|作成先と既存サブネットを確認し、必要なサービスを利用登録する。テスト用グループ内にSQLを先に作り、成功したら他のリソースを作る|`run-ledger.json`の`deployments`・`inventory`・`managedGroups`・`ownedExternalResources`|
|Capture|リソース・子リソース・ログ項目・診断設定を取得する|同じ記録の`scopes`|

SQLは1つ目のサブスクリプションで作ります。`A-R3` の地域から試し、AzureがSQLの新規作成を地域制限で拒否した場合だけ、`$Locations` にある別の地域へ進みます。サーバーと子DBは同じ地域に作ります。候補を使い切ると停止します。Private Endpointを含む場合は、2つ目のサブスクリプションでも `Microsoft.Storage` を利用登録します。

SQLの提供状況だけを調べる例は `az sql db list-editions --subscription $subscription1 --location japaneast --available --edition Basic --dtu 5 -o table` です。東日本で提示されるBasic 5 DTUを表示します。実際に新しいSQLサーバーを作成できるかはDeployが確認するため、このコマンドの手動実行は任意です。

PlanとDeployは、同じ設定・PS1・ARMテンプレートで実行します。作成記録は`runs/<RunId>/run-ledger.json`へ出ます。

## 4. 旧設定を確認して移行テストへ進む

Captureの結果を読み、会社ポリシーで旧診断設定が付いたことを確かめます。

|結果|意味と確認する内容|
|---|---|
|`READ_ONLY_CAPTURED`|取得成功。`diagnosticSettings.value`に旧ワークスペースの`workspaceId`を持つ設定があるか確かめる|
|`EXPECTED_UNSUPPORTED`|そのリソースは診断設定に非対応|
|`NO_EXPORTABLE_CATEGORIES`|取得した一覧にログ・メトリックの項目がない|
|`FAILED`・`UNRESOLVED`|取得失敗か未確認。`resourceId`と`actualErrorCode`を調べる|

`diagnosticSettings.value`が空なら、取得時点で診断設定はありません。DCR関連付けはCaptureに含まれないため、VM・VMSS側で別に確認します。スクリプトはDCR1本と、DCR・Application Insights用Log Analyticsを作りますが、このDCRが移行元の旧DCRとは限りません。

## 途中で失敗した場合と後片付け

API通信は1回につき最大5分待ちます。作成状態を返すリソースは経過時間で打ち切らず、AzureがSucceeded・Failed・Canceledを返すまで状態を調べます。作成開始から6時間後は新しい変更を始めません。途中で止まったらリソースと作成記録を確認し、再作成には別のRunIdを使います。

削除用スクリプトはありません。Firewallを作った場合は、`ownedExternalResources`にある今回の3件を、Firewall本体→Public IP→Firewall Policyの順で個別に削除します。削除前にIDと`fixtureRunId`タグが今回のRunIdに一致することを確認します。外部deploymentの履歴は`deployments`の`external=true`のIDで確認できます。**既存VNetのグループ全体は削除しません。** その後、専用リソースグループと、残った管理用グループを削除します。AKSで使うマネージドIDへ付けたPrivateSubnetのNetwork Contributorロールは、グループ削除後も残ります。

Azureサービスの利用登録は戻しません。過去版で作った環境は、その作成記録とPS1・ARMテンプレートで扱います。

移行テストで作った保存先Storageにコンテナーが残ると、不変性の機能によりグループ削除が拒否される場合があります。保存先を含む片付けは、[総合テスト手順の「片付ける」](INTEGRATION_TEST.md#6-片付ける)を参照してください。
