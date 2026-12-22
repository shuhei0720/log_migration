# 診断設定・VMログの段階移行

Azureの診断設定とVM・VMSSのログ送信先を移行します。実行するスクリプトは`migration/`にまとめています。PowerShell 7とAzure CLIを使います。

|資料・フォルダ|用途|
|---|---|
|[移行スクリプトの使い方](migration/README.md)|設定する変数・CSV・実行順・再開・切り戻し|
|[本番作業後のチェックリスト](migration/POST_MIGRATION_CHECKS.md)|旧設定の削除後に、移行結果を確認して作業完了を判定する|
|[App Serviceの再起動の検証結果](migration/APP_SERVICE_RESTART.md)|診断設定の追加・削除でApp Serviceが再起動するか、移行作業への影響|
|[ロックがある場合の対応案](migration/LOCK_OPTIONS.md)|旧設定にロックが効く場合の対応案（作業中だけ外す案2を採用）と、担当者への連絡文のテンプレート|
|[コード学習ガイド](migration/CODE_LEARNING.md)|コードを上から読み、各部分の処理を理解する|
|[環境別CSVの作成](tools/README.md)|管理グループとalert用リソースグループから、移行先の名前を作る|
|[独自の診断設定の調査](tools/CUSTOM_DIAGNOSTICS.md)|1つのサブスクリプションで、移行対象のリソースにある独自の診断設定の割合と送り先の種類を調べる|
|[ロックと拒否割り当ての調査](tools/LOCKS.md)|targets.csvのサブスクリプションで、移行の作業を止めるロックと拒否割り当てを調べる|
|[作業中だけロックを外す](tools/LOCK_RELEASE.md)|作業の最初に削除ロック・読み取り専用ロックを記録して外し、最後に同じ設定で付け直す|
|[利用者が削除する場合の事前準備](tools/PREPARE_OWNER_CLEANUP.md)|案3で、適用除外・Automationの除外一覧・保存先（VMがあれば新DCR）を基盤側で作り、利用者の削除後に確認する|
|[既存のログ設定を削除する（利用者向け）](tools/OWNER_CLEANUP.md)|案3で、利用者がロックを外し、Hub宛ての診断設定と旧DCRの関連付けを削除し、ロックを戻す|
|[実行時間の見積り](tools/ESTIMATE.md)|管理グループ配下の件数を読み取り、移行スクリプトの実行時間を見積もる|
|[App Serviceのあり・なし別の見積り](tools/ESTIMATE_APPSERVICE.md)|サブスクリプションをApp Serviceのあり・なしに分けて件数を数え、実行時間を見積もる|
|[App Serviceのあり・なし別の見積り結果](tools/ESTIMATE_APPSERVICE_RESULT.md)|dev・stg・prodをWebアプリのあり・なしに分けて求めた移行スクリプトの実行時間|
|[実行時間の見積り結果](tools/ESTIMATE_RESULT.md)|dev・stg・prodの本番件数から求めた移行スクリプトの実行時間|
|[テスト環境の作成](test-environment/README.md)|既存VNetと会社ポリシーを使い、移行テスト用のリソースを作る|
|[2サブスクリプションでの総合テスト手順](test-environment/INTEGRATION_TEST.md)|正常系と、複製後・旧設定削除後の切り戻しを確認する|
|`tests/`|Azureへの通信を試験用の応答に置き換えて、コードを検証する|
|`archive/original/`|改修前のスクリプトと入力CSVを保管する|

原本の[log_migration.ps1](archive/original/log_migration.ps1)と[入力CSV](archive/original/log_migration_targets.csv)は、内容を変えずに保管しています。
