# 診断設定・VMログの段階移行

Azureの診断設定とVM・VMSSのログ送信先を移行します。実行するスクリプトは`migration/`にまとめています。PowerShell 7とAzure CLIを使います。

## フォルダ構成

```text
migration/          本番で実行する移行スクリプト（正本）と使い方（README.md）
  docs/             移行の補足資料（手動確認・作業後チェック・コード解説・App Serviceの再起動）
  locks/            ロックがある場合：移行の作業中だけロックを外すツール
  owner_prepare/    利用者が削除する場合：基盤側の事前準備
  owner_cleanup/    利用者が削除する場合：利用者へ渡すフォルダ。Cloud Shellで既存のログ設定を削除する
tools/              移行の前後で使う補助ツール。スクリプトと説明を用途ごとのフォルダにまとめる
  targets/          targets.csvの作成と、作業日程の通知
  survey/           移行前の調査と、実行時間の見積り
  locks/            ロックがある場合の対応案と調査
test-environment/   会社の環境での総合テスト（テスト用リソースの作成と手順）
tests/              Azureに接続しない自動テスト
```

## 移行の手順

|資料|用途|
|---|---|
|[移行スクリプトの使い方](migration/README.md)|設定する変数・CSV・実行順・再開・切り戻し|
|[移行先に届いたログの手動確認](migration/docs/MANUAL_LOG_CHECK.md)|step3の前に、App Service・Blob・VMのログが新しい送信先に届いたことをAzure portalで確かめる|
|[本番作業後のチェックリスト](migration/docs/POST_MIGRATION_CHECKS.md)|旧設定の削除後に、移行結果を確認して作業完了を判定する|
|[コード学習ガイド](migration/docs/CODE_LEARNING.md)|コードを上から読み、各部分の処理を理解する|

## 移行前の準備と調査

|資料|用途|
|---|---|
|[環境別CSVの作成](tools/targets/README.md)|管理グループとalert用リソースグループから、移行先の名前を作る|
|[既存利用者への作業日程の通知](tools/targets/NOTICE_SCHEDULE.md)|作業日時ごとの対象と、作成するストレージアカウント・Log Analyticsの名前を通知する|
|[独自の診断設定の調査](tools/survey/CUSTOM_DIAGNOSTICS.md)|1つのサブスクリプションで、移行対象のリソースにある独自の診断設定の割合と送り先の種類を調べる|
|[移行スクリプトが扱えない旧診断設定の調査](tools/survey/MIGRATION_RISKS.md)|各環境の管理グループ配下の全サブスクリプションで、移行スクリプトが取りこぼす・止まる・ほかの送信まで止める旧診断設定を調べる|
|[実行時間の見積り](tools/survey/ESTIMATE.md)|管理グループ配下の件数を、App ServiceのWebアプリのあり・なしに分けて読み取り、移行スクリプトの実行時間を見積もる|
|[実行時間の見積り結果](tools/survey/ESTIMATE_RESULT.md)|dev・stg・prodをWebアプリのあり・なしに分けて求めた移行スクリプトの実行時間|
|[診断設定の変更とApp Serviceの再起動](migration/docs/APP_SERVICE_RESTART.md)|診断設定の追加・削除でApp Serviceが再起動するか、移行作業への影響|

## ロックがある場合

|資料|用途|
|---|---|
|[ロックがある場合の対応案](tools/locks/LOCK_OPTIONS.md)|旧設定にロックが効く場合の対応案と、3つの選択肢から選んでもらう担当者への連絡文のテンプレート（基盤側が作業中だけ外す案2を勧める）|
|[ロックと拒否割り当ての調査](tools/locks/LOCKS.md)|targets.csvのサブスクリプションで、移行の作業を止めるロックと拒否割り当てを調べる|
|[作業中だけロックを外す](migration/locks/LOCK_RELEASE.md)|作業の最初に削除ロック・読み取り専用ロックを記録して外し、最後に同じ設定で付け直す|
|[利用者が削除する場合の事前準備](migration/owner_prepare/README.md)|案3で、適用除外・Automationの除外一覧・保存先（VMがあれば新DCR）を基盤側で作り、利用者の削除後に確認する|
|[既存のログ設定を削除する（利用者向け）](migration/owner_cleanup/README.md)|案3で、利用者がロックを外し、Hub宛ての診断設定と旧DCRの関連付けを削除し、ロックを戻す|

## テスト

|資料|用途|
|---|---|
|[テスト環境の作成](test-environment/README.md)|既存VNetと会社ポリシーを使い、移行テスト用のリソースを種類を選んで作る|
|[2サブスクリプションでの総合テスト手順](test-environment/INTEGRATION_TEST.md)|正常系と、複製後・旧設定削除後の切り戻しを確認する|
|[ロック解除のテストケース](test-environment/LOCK_RELEASE_TEST_CASES.md)|作業中だけロックを外すツールを、正常系・異常系で確認する|
|[利用者削除のテストケース](test-environment/OWNER_CLEANUP_TEST_CASES.md)|基盤側の事前準備と、利用者が既存のログ設定を削除するツールを、正常系・異常系で確認する|
|`tests/`|Azureへの通信を試験用の応答に置き換えて、コードを検証する|
