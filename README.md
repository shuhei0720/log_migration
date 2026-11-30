# 診断設定・VMログの段階移行

Azureの診断設定とVM・VMSSのログ送信先を移行します。実行するスクリプトは`migration/`にまとめています。PowerShell 7とAzure CLIを使います。

|資料・フォルダ|用途|
|---|---|
|`migration/README.md`|設定する変数・CSV・実行順・再開・切り戻し|
|`migration/POST_MIGRATION_CHECKS.md`|旧設定の削除後に、移行結果を確認して作業完了を判定する|
|`migration/CODE_LEARNING.md`|コードを上から読み、各部分の処理を理解する|
|`tools/README.md`|管理グループとalert用リソースグループから、移行先の名前を作る|
|`test-environment/README.md`|既存VNetと会社ポリシーを使い、移行テスト用のリソースを作る|
|`test-environment/INTEGRATION_TEST.md`|2サブスクリプションで正常系と、複製後・旧設定削除後の切り戻しを確認する|
|`tests/`|Azureへの通信を試験用の応答に置き換えて、コードを検証する|
|`archive/original/`|改修前のスクリプトと入力CSVを保管する|

原本の`archive/original/log_migration.ps1`と`archive/original/log_migration_targets.csv`は、内容を変えずに保管しています。
