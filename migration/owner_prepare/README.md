# 利用者が削除する場合の事前準備（案3）

[prepare_owner_cleanup.ps1](prepare_owner_cleanup.ps1)は、[対応案](../../tools/locks/LOCK_OPTIONS.md)の案3で使う基盤側のツールです。利用者が既存のログ設定を削除する前に、基盤側で準備します。

|作るもの|内容|
|---|---|
|ポリシーの適用除外|3件。削除した旧設定がポリシーで作り直されないようにする|
|Automationの除外一覧|`ExcludedSubscriptionIds`へSub IDを追加する。旧DCRの関連付けが付け直されないようにする|
|保存先|リソースグループ、Log Analytics、ストレージ（旧設定のあるリソースの地域ごと）、Event・Syslogテーブル|
|新DCR|旧DCRの関連付けがあるVMがあり、`VmLogDestination`が`Log`の場合だけ|

設定値は移行スクリプトのstep1と同じです。新しい診断設定と新DCRの関連付けは作りません。旧設定の削除とロックの操作もしません。

## 実行する

`targets.csv`と`common.ps1`は、移行スクリプトと同じ指定で使います。

```powershell
az login

# 事前準備。結果がすべてOKなら、利用者へ削除を依頼する。
pwsh.exe -NoProfile -File .\migration\owner_prepare\prepare_owner_cleanup.ps1 -Action Prepare

# 利用者から完了の連絡を受けたら、旧設定が残っていないか確認する（読み取りだけ）。
pwsh.exe -NoProfile -File .\migration\owner_prepare\prepare_owner_cleanup.ps1 -Action Check
```

一部のサブスクリプションだけ扱う場合は、PowerShell 7から`.\migration\owner_prepare\prepare_owner_cleanup.ps1 -Action Prepare -SubscriptionIds 'Sub ID 1', 'Sub ID 2'`のように指定します。

|`-Action`|内容|結果のCSV|
|---|---|---|
|`Prepare`|上の表のものを、記録してから作り、読み直して確かめる|`migration/generated/prepare_owner_prepare_<環境>.csv`|
|`Check`|旧診断設定・旧DCRの関連付けが残っていればNGにする。旧DCRの関連付けは、HubのDCRから探す|`prepare_owner_check_<環境>.csv`|

記録は`migration/records/<環境>/prepare/<Sub ID>.json`に置きます。移行スクリプトの作業記録とは分けています。

## 確かめることと止める場合

移行スクリプトのstep1と同じく、サブスクリプションが`Enabled`か、MFA、移行元、ポリシーの割り当て、保存先の地域・名前を確かめます。記録してから書き込み、同じ設定は書き込みません。途中で止まった場合は、もう一度実行します。NGのサブスクリプションは止め、ほかは続けます。

- 作る名前のLog Analytics・ストレージがすでにある場合は、地域だけを確かめ、保持期間などの設定を変えません。Log Analyticsの作成済みのテーブルも変えず、ないテーブルだけ作ります。地域が違えば、そのサブスクリプションは何も作らずに止めます。
- 旧設定（旧診断設定・旧DCRの関連付け）に効くロックでは止めません。作る保存先・適用除外・DCRに効くロックがあれば止めます。
- 診断設定を作らないため、診断設定の空き枠や名前では止めません。Log Analytics自身のログを送るためだけの東日本のストレージは作りません。

## 利用者へ渡すもの

`migration/owner_cleanup/`フォルダ（`owner_cleanup.ps1`と手順の`README.md`）だけを渡します。利用者はCloud Shellで実行し、設定を変える必要はありません。

`owner_cleanup.ps1`は、3環境の移行元のLog Analytics・旧DCR・ポリシーの割り当てを持ち、サブスクリプション名に入った環境名（`prod`・`stg`・`dev`、devは`sand`の場合もある）から環境を決めます。名前に環境名がない、または2つ以上ある場合は止まります。移行元・旧DCR・割り当てを変える場合は、`common.ps1`と`owner_cleanup.ps1`の両方を直します。
