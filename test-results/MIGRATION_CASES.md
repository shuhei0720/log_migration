# 実施したテスト

2026年11月29日の4サブスクリプション試験を記載します。Windows上のPowerShell 7.5.4を使用しています。**機能試験・全原票回収・作成リソースの撤去は完了しました。利用登録2件の解除完了待ちは、ご指示により省略しています。** 以前の成功は今回へ加えません。

## 異常時の停止・再実行・切り戻し

表の「合格」は、意図した停止と復帰を実際に確認した結果です。書込みの要求数と成功数は区別します。各IDの原票と実行版は[検証記録JSON](RELEASE_CHECKS.json)へまとめます。

|確認すること|実際に確認した動き|結果|記録ID|
|---|---|---|---|
|診断設定数の上限|既存5件では変更前に停止。4件へ戻すと追加可能と判定。別サブスクリプションの確認は続行|合格|R01|
|新しい診断設定名の重複|重複先は変更前に停止し、ほか3つは複製。原因解消後の再実行で全体を完了|合格|R03|
|事前確認後に増えた旧設定|複製時に探し直し、追加した旧診断設定を処理対象に含めた|合格|R02・N01|
|複製中の実プロセス停止|一部が作成された状態で停止。その先だけ切り戻し、同じ記録で再開。旧設定と対象外の設定を維持|合格|R04|
|複製済みの再実行|業務設定の書込み・サービス利用登録が0件。4つの作業記録も変更なし|合格|R05|
|新設定の値が違う状態で旧削除|確認が不一致を検出し、全サブスクリプションの旧削除が0件。値を戻した後は確認成功|合格|R06|
|1つの作業記録だけ不正|その先だけ保留し、ほか3つを切り戻し。不正な記録を元へ戻すと残りも完了|合格|R07|
|旧削除中の実プロセス停止|旧関連1件が削除された後に停止。削除を再開せず直接切り戻し、旧229設定を元のID・値へ復元|合格|N02|
|作業前からあるDCRと関連付け|切り戻しで、作業前のDCR本体と別DCRを参照していた関連付けの値を再現|合格|N02|
|旧削除の途中で1つだけ拒否|該当先は拒否後の処理を停止し、ほかは続行。解除後の再実行は未完了先だけを処理し、旧229設定を削除|合格|N03|
|完了済みの旧削除先を再実行|上記再実行で、完了済み3サブスクリプションへの書込み0件。最終確認も読取りのみ|合格|N03|
|指定した1つだけ切り戻す|旧61設定を復元し、ほか3つの削除済み状態を維持。他のサブスクリプションへの書込み0件|合格|N04|
|切り戻し前に1つの新設定が変更済み|変更先だけ書込み前に停止し、ほかは続行。試験で変更した値を元へ戻した後、その先も切り戻せた|合格|N05・N06|
|旧復元の途中で1つだけ拒否|復元1件成功後に次が拒否されると、その後の書込みと新設定の解除が0件。解除後の再実行で旧229設定すべてを復元|合格|N06|
|既存保存先の値の維持|旧229設定の全工程・切り戻し後も、再利用7記録と作業前のDCR・関連付けの値が一致|合格。最後の正常通しでも確認|N01・N06|
|診断側・VM側の作成指定|Storage／Log／None／空欄と、VM側Log／None／空欄の12通り。省略側も保存先は用意し、最後に旧送信を終了する|12通りとも複製・旧削除・切り戻しまで確認|F01|
|適用除外1件が欠けた最終確認|欠損2件の一方としてNGを検出。保存した元の値へ戻すとすべてOK。確認処理の書込み0件|合格|F02|
|Log Analytics自身の新診断が欠けた最終確認|欠損2件の一方としてNGを検出。保存した元の値へ戻すとすべてOK。確認処理の書込み0件|合格|F02|

旧削除の途中拒否では、書込み要求163回のうち成功した旧DELETEは162回で、残り1回は拒否でした。拒否解除後に残り67件を削除し、旧229件の不在、対象外9設定、再利用7記録、4つの作業記録の不変を照合しました。

## 最後の正常通し

4サブスクリプション・旧284設定で、事前確認、複製、確認、旧設定削除、最終確認の5工程が成功しました。各工程の実測秒数は[検証結果](REPORT.md)に記載します。旧284設定への切り戻しと全原票回収も完了しました。

|確認すること|合格条件|結果|記録ID|
|---|---|---|---|
|現在の対象を確認|事前確認の全対象が妥当。複製時の再調査で追加対象も含める|合格|NORMAL01|
|旧設定を保ったまま複製|ログ・メトリック・格納方式と送信先が指定どおり。対象外と旧設定を変更しない|合格|NORMAL02|
|旧設定削除前の確認|step2の全行がOK。保存先・DCR・関連付け・適用除外も一致する|合格|NORMAL03|
|旧送信の終了|記録した旧診断・旧関連が全件不在。再調査でも旧送信がない|合格|NORMAL04|
|移行後の最終確認|step4の598行がすべてOK。Azureへの書込み0件|合格|NORMAL05|
|元の状態へ復元|旧設定のIDと値、対象外、再利用した設定、作業記録の作業前の値が一致する|合格|NORMAL06|

## 配布手順を2サブスクリプションで実行

公開している[総合テスト手順](../test-environment/INTEGRATION_TEST.md)を、追加した18リソースで実行しました。[確認表81行](../test-environment/INTEGRATION_TEST_CASES.md)と[本番用8項目](../migration/POST_MIGRATION_CHECKS.md)を使い、全行を実際の設定・作業記録・保存した表示と照合しました。選択した条件の未確認は0件です。11月28日に実施した別の2サブスクリプション試験とは別です。**11回の実行と確認表81項目・本番用8項目の照合は成功しました。**

|手順|公開スクリプトの実行|秒|結果|
|---|---|---:|---|
|T01|precheck|56.341|成功|
|T02|step1_copy|433.616|成功|
|T02|step2_verify|145.190|成功|
|T03|rollback（1つを指定）|564.275|成功|
|T04|rollback（全体）|577.953|成功|
|T05|precheck|52.902|成功|
|T05|step1_copy|361.551|成功|
|T05|step2_verify|144.479|成功|
|T05|step3_delete|787.635|成功|
|T05|step4_final_check|217.641|成功|
|T06|rollback（全体）|2060.655|成功|


この2サブスクリプションの旧196設定は、同じサブスクリプションに残した既存167設定と、追加リソースへ用意した29設定の合計です。新198記録は診断180・関連10・DCR2・適用除外6。複製後の確認は最初の回222行、保存先を入れ替えた回214行、最終確認410行がすべてOKでした。

保存先22項目を2ケースで確認し、8回の手順表示も旧196設定の実IDと照合しました。この追加試験で選択しなかったNone・空欄・旧関連0・既存同名DCRなどの条件は、この回の成功数へ含めません。それらは上の4サブスクリプション試験の別ケースで確認しています。VNet・サブネットのアドレス・委任・NSG・ルートテーブルは維持しました。接続資源の作成・削除に伴うNICやPEの参照増減は設定変更と区別して記録しています。

## リソース別の範囲

要求44タイプと、別IDの子5タイプで移行を確認しました。旧272診断IDから型を集計し、複製・削除・切り戻しの全ID照合と対応付けています。SQL master、Foundry project、Web・Function slotも実IDを確認しました。親だけの成功を子へ流用していません。

|要求タイプ|今回の結果|
|---|---|
|`microsoft.codesigning/codesigningaccounts`|未作成：全月料金・有料オファーの利用条件を未確認|
|`microsoft.web/sites/slots`|移行確認|
|`microsoft.network/natgateways`|移行確認|
|`microsoft.databricks/workspaces`|未作成：今回の作成対象から除外|
|`microsoft.app/containerapps`|移行確認|
|`microsoft.app/jobs`|移行確認|
|`microsoft.app/managedenvironments`|移行確認|
|`microsoft.servicebus/namespaces`|移行確認|
|`microsoft.web/hostingenvironments`|未作成：今回の再試験対象外|
|`microsoft.communication/communicationservices`|移行確認|
|`microsoft.network/dnsresolverpolicies`|移行確認|
|`microsoft.network/expressroutecircuits`|未作成：回線契約・料金・撤去条件を未確認|
|`microsoft.automation/automationaccounts`|移行確認|
|`microsoft.relay/namespaces`|移行確認|
|`microsoft.botservice/botservices`|移行確認|
|`microsoft.cache/redis`|未作成：今回の作成対象から除外|
|`microsoft.sql/servers`|移行確認|
|`microsoft.sql/servers/databases`|移行確認|
|`microsoft.search/searchservices`|移行確認|
|`microsoft.web/serverfarms`|移行確認|
|`microsoft.web/sites`|移行確認|
|`microsoft.logic/workflows`|移行確認|
|`microsoft.recoveryservices/vaults`|移行確認|
|`microsoft.web/connections`|移行確認|
|`microsoft.compute/virtualmachinescalesets`|移行確認|
|`microsoft.network/loadbalancers`|移行確認|
|`microsoft.compute/disks`|移行確認|
|`microsoft.app/sessionpools`|移行確認|
|`microsoft.containerregistry/registries`|移行確認|
|`microsoft.containerservice/managedclusters`|未作成：今回の低料金構成では選択せず|
|`microsoft.insights/datacollectionrules`|移行確認|
|`microsoft.monitor/accounts`|移行確認|
|`microsoft.apimanagement/service`|移行確認|
|`microsoft.bing/accounts`|未作成：退役により新規検証せず|
|`microsoft.cache/redisenterprise`|移行確認|
|`microsoft.dbforpostgresql/flexibleservers`|移行確認|
|`microsoft.documentdb/databaseaccounts`|移行確認|
|`microsoft.network/applicationgateways`|未作成：今回の低料金構成では選択せず|
|`microsoft.insights/components`|移行確認|
|`microsoft.operationalinsights/workspaces`|移行確認|
|`microsoft.network/azurefirewalls`|未作成：今回の低料金構成では選択せず|
|`microsoft.network/dnszones`|診断設定非対応を確認|
|`microsoft.network/networksecuritygroups`|移行確認|
|`microsoft.network/privatednszones`|診断設定非対応を確認|
|`microsoft.network/virtualnetworks`|移行確認|
|`microsoft.kusto/clusters`|未作成：今回の低料金構成では選択せず|
|`microsoft.network/privateendpoints`|移行確認|
|`microsoft.compute/virtualmachines`|移行確認|
|`microsoft.network/networkinterfaces`|移行確認|
|`microsoft.network/publicipaddresses`|移行確認|
|`microsoft.eventgrid/systemtopics`|移行確認|
|`microsoft.keyvault/vaults`|移行確認|
|`microsoft.storage/storageaccounts`|移行確認|
|`microsoft.machinelearningservices/workspaces`|移行確認|
|`microsoft.cognitiveservices/accounts/projects`|移行確認|
|`microsoft.cognitiveservices/accounts`|移行確認|

追加した子5タイプは、Storageの`blobServices`・`fileServices`・`queueServices`・`tableServices`と、Redisの`microsoft.cache/redisenterprise/databases`です。未選択のタイプを作成不能と判定したものではなく、過去の成功も今回へ加えていません。

## Azureへ通信しない試験

|試験|結果|区分|
|---|---|---|
|公開模擬試験|122ケース・2,139判定が成功|Linux上のPowerShell 7.5.4。Azureの応答を試験用の値に置換|
|4サブスクリプション向けの切り戻し|18ケース・2,038判定が成功|Linux上のPowerShell 7.5.4。実機件数とは別|
|共通ファイル欠落時の起動|追加5ケースが成功。指定の停止・外部通信0を確認|Windows上のPowerShell 7.5.4|

作成リソースは全撤去しました。費用の反映額と、利用登録の最終観測状態については[検証結果](REPORT.md)と検証記録JSONを参照してください。過去の試験は[日付付きの履歴](../archive/test-results/HISTORY.md)に分け、今回の結果へ合算しません。
