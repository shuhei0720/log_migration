# 利用者が削除する場合の事前準備（案3）

[prepare_owner_cleanup.ps1](prepare_owner_cleanup.ps1)は、[対応案](../locks/LOCK_OPTIONS.md)の案3で使う基盤側のツールです。利用者が既存のログ設定を削除する前に、基盤側で準備します。正本（`migration/`）は変更しません。

|作るもの|内容|
|---|---|
|ポリシーの適用除外|3件。削除した旧設定がポリシーで作り直されないようにする|
|Automationの除外一覧|`ExcludedSubscriptionIds`へSub IDを追加する。旧DCRの関連付けが付け直されないようにする|
|保存先|リソースグループ、Log Analytics、ストレージ（旧設定のあるリソースの地域ごと）、Event・Syslogテーブル|
|新DCR|旧DCRの関連付けがあるVMがあり、`VmLogDestination`が`Log`の場合だけ|

設定値は正本のstep1と同じです。新しい診断設定と新DCRの関連付けは作りません。旧設定の削除とロックの操作もしません。

## 実行する

`targets.csv`と`common.ps1`は、正本と同じ指定で使います。

```powershell
az login

# 事前準備。結果がすべてOKなら、利用者へ削除を依頼する。
pwsh.exe -NoProfile -File .\tools\owner_cleanup\prepare_owner_cleanup.ps1 -Action Prepare

# 利用者から完了の連絡を受けたら、旧設定が残っていないか確認する（読み取りだけ）。
pwsh.exe -NoProfile -File .\tools\owner_cleanup\prepare_owner_cleanup.ps1 -Action Check
```

一部のサブスクリプションだけ扱う場合は、PowerShell 7から`.\tools\owner_cleanup\prepare_owner_cleanup.ps1 -Action Prepare -SubscriptionIds 'Sub ID 1', 'Sub ID 2'`のように指定します。

|`-Action`|内容|結果のCSV|
|---|---|---|
|`Prepare`|上の表のものを、記録してから作り、読み直して確かめる|`migration/generated/prepare_owner_prepare_<環境>.csv`|
|`Check`|旧診断設定・旧DCRの関連付けが残っていればNGにする。旧DCRの関連付けは、HubのDCRから探す|`prepare_owner_check_<環境>.csv`|

記録は`migration/records/<環境>/prepare/<Sub ID>.json`に置きます。正本の作業記録とは分けています。

## 正本と同じ点・違う点

正本と同じく、サブスクリプションが`Enabled`か、MFA、移行元、ポリシーの割り当て、保存先の地域・名前を確かめます。記録してから書き込み、同じ設定は書き込みません。作業前からある保存先は、設定を変えません。途中で止まった場合は、もう一度実行します。NGのサブスクリプションは止め、ほかは続けます。

違う点は次のとおりです。

- 旧設定（旧診断設定・旧DCRの関連付け）に効くロックでは止めません。作る保存先・適用除外・DCRに効くロックがあれば止めます。
- 診断設定を作らないため、診断設定の空き枠や名前では止めません。Log Analytics自身のログを送るためだけの東日本のストレージは作りません。

`tests/owner-prepare-smoke.ps1`で、正本のstep1と同じIDへ同じ値を書くことを確かめています。

## 利用者へ渡すもの

`migration/common.ps1`（`$environment`と移行元を合わせたもの）、`tools/owner_cleanup/owner_cleanup.ps1`、[利用者向けの手順](OWNER_CLEANUP.md)を、同じフォルダ構成で渡します。`targets.csv`は要りません。

## 実機での確認結果

テスト用のサブスクリプションで確認しました。旧設定は、Hub宛ての診断設定3件とHubのDCRへの関連付け2件です。VMとリソースグループの削除ロック、旧設定のあるNSGの読み取り専用ロックを付けています。

|確かめたこと|結果|
|---|---|
|`Prepare`|旧設定に効くロックがあっても止まらず、13件（適用除外3件、除外一覧、保存先8件、新DCR）を作る。スポークに新しい診断設定・関連付けは作らない|
|もう一度`Prepare`|すべて変更なし|
|`Check`（利用者の削除前）|旧設定5件をNG|
|`Check`（利用者の削除後）|OK|
