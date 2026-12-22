# 作業中だけロックを外す

[migration_locks.ps1](migration_locks.ps1)は、[対応案](LOCK_OPTIONS.md)の案2のツールです。移行の作業の最初に削除ロック（`CanNotDelete`）と読み取り専用ロック（`ReadOnly`）を記録して外し、作業の最後に記録した設定で付け直します。正本（`migration/`）は変更しません。

## 実行する

移行と同じアカウントでログインし、正本の手順の前後に実行します。エラーやNGがあれば、次へ進みません。

```powershell
az login

# 最初に、ロックを記録して外す。
pwsh.exe -NoProfile -File .\tools\locks\migration_locks.ps1 -Action Remove

# 正本の手順どおりに実行する。
pwsh.exe -NoProfile -File .\migration\precheck.ps1
pwsh.exe -NoProfile -File .\migration\step1_copy.ps1
pwsh.exe -NoProfile -File .\migration\step2_verify.ps1
pwsh.exe -NoProfile -File .\migration\step3_delete.ps1

# 最後に、記録した設定でロックを付け直し、戻し忘れがないか確かめる。
pwsh.exe -NoProfile -File .\tools\locks\migration_locks.ps1 -Action Restore
pwsh.exe -NoProfile -File .\tools\locks\migration_locks.ps1 -Action Check

# 移行後の設定全体を確認する。読み取りだけのため、ロックを戻した後に実行できる。
pwsh.exe -NoProfile -File .\migration\step4_final_check.ps1
```

切り戻しも同じく、`rollback.ps1`の前に`Remove`、`rollback_check.ps1`の後に`Restore`と`Check`を実行します。一部のサブスクリプションだけ切り戻す場合は、`rollback.ps1`と同じSub IDを`-SubscriptionIds`に指定し、ほかのサブスクリプションのロックを外さないようにします。

```powershell
# PowerShell 7から実行する。複数のSubは'Sub ID 1', 'Sub ID 2'のように指定する。
.\tools\locks\migration_locks.ps1 -Action Remove -SubscriptionIds '対象Sub ID'
.\migration\rollback.ps1 -SubscriptionIds '対象Sub ID'
.\migration\rollback_check.ps1 -SubscriptionIds '対象Sub ID'
.\tools\locks\migration_locks.ps1 -Action Restore -SubscriptionIds '対象Sub ID'
.\tools\locks\migration_locks.ps1 -Action Check
```

|`-Action`|内容|結果のCSV|
|---|---|---|
|`Remove`|`targets.csv`のサブスクリプションで、移行で変更する対象か、その親に付いた削除ロック・読み取り専用ロックを記録してから外す|`migration/generated/locks_remove_<環境>.csv`|
|`Restore`|記録のあるサブスクリプションで、記録した設定（種類・メモ・所有者）でロックを作り、読み直して確かめる|`locks_restore_<環境>.csv`|
|`Check`|記録が残っている（外したまま）ロックをNGにする。Azureへは読み取りだけ|`locks_check_<環境>.csv`|

外す対象は、事前確認がロックを調べる対象と同じです。旧設定、作業記録の旧設定・新設定・保存先、保存先のリソースグループ、Log Analyticsとテーブル、新DCR、ストレージです。記録は`migration/records/<環境>/locks/<Sub ID>.json`に置き、すべて戻すと`locks/restored/`へ移します。

## 止める場合と飛ばす場合

正本と同じく、サブスクリプションごとに止め、ほかのサブスクリプションは続けます。

|場合|動作|
|---|---|
|種類を確認できないロック（削除・読み取り専用・`NotSpecified`以外）がある|そのサブスクリプションのロックは1件も外さない|
|サブスクリプションが`Enabled`でない、トークンにMFAがない|外す・戻す前に止める|
|作業中に、同じロックが別の値で付け直された|`Remove`では外し、戻すときは最初に記録した値を使う。`Restore`では上書きせずNGにする|
|作業中に、ロックの場所のリソース・リソースグループが削除された|`Restore`で戻さず、`SKIP`にする|
|記録の環境・サブスクリプションが違う|そのサブスクリプションを扱わない|
|途中で止まった（エラー、強制終了）|同じ`-Action`をもう一度実行する。`Remove`は外す前に記録を書くため、外したロックは必ず記録に残る。`Restore`は戻し済みのロックを作り直さない|

`Restore`でNGが残ったサブスクリプションは、記録を残します。原因を直してから、もう一度`Restore`を実行します。戻し済みのロックは作り直しません。

## 注意すること

- 外している間は、ロックの場所（リソースグループやサブスクリプション全体）のリソースを削除できます。読み取り専用ロックの場合は、変更もできます。サブスクリプション全体のロックを外した場合は、結果に表示します。
- Azure Backupやポリシーなどで、作業中にロックが付け直されることがあります。先に[ロックの調査](LOCKS.md)の`Recreate`列を確認します。付け直された場合、正本の手順はロックでNGになるため、もう一度`Remove`を実行してから続けます。
- 拒否割り当ては、このツールでは外せません。先に[拒否割り当ての調査](LOCKS.md)で確認します。

## 実機での確認結果

テスト用のサブスクリプションで、正本の手順と組み合わせて2回確認しました。

1回目は、削除ロック4件（移行元のリソースグループ、旧設定のあるNSG、保存先のリソースグループ、旧設定のないNSG）を付けました。

|確かめたこと|結果|
|---|---|
|`Remove`|旧設定・保存先に効く3件を記録して外す。旧設定のないNSGのロックは残す。直後のprecheckはOK|
|作業中に、移行元のリソースグループのロックが別の値で付け直された|step3がロックでNGになり、旧設定を削除しない。もう一度`Remove`で外し、最初に記録した値を残す|
|作業中に、ロックのあったNSGを削除|step2・step3はOK。`Restore`でそのロックを`SKIP`にする|
|`Restore`の前に、保存先のリソースグループへ別の値のロックが付けられた|`Restore`は上書きせずNG。記録を残し、`Check`も別の値としてNG。そのロックを消して再実行するとOK|
|すべて戻した後|最初に記録した値で戻り、記録は`restored/`へ移る。`Check`・step4はOK|
|step3の後の切り戻し|ロックがあるとrollbackはNG。`Remove -SubscriptionIds`で作業記録から2件を外すと、rollback・rollback_checkはOK。`Restore`で戻る|

2回目は、読み取り専用ロック3件（保存先のリソースグループ、旧設定のあるNSG、旧設定のないNSG）と削除ロック1件（移行元のリソースグループ）を付けました。

|確かめたこと|結果|
|---|---|
|`Remove`の前のprecheck|旧設定・保存先に効く3件でNG|
|`Remove`|1件目を外した直後の読み直しで外す前の内容が返り、NGで止まった。残りの2件は外さず、記録には3件とも残る。この結果から、読み直しを待つようにした|
|もう一度`Remove`|残りの2件を外す。旧設定のないNSGの読み取り専用ロックは残す。直後のprecheckはOK|
|step1〜step3|OK|
|`Restore`・`Check`・step4|3件とも記録した種類・メモで戻り、OK。読み取り専用ロックを戻した後も、step4はOK|
|step3の後の切り戻し|ロックがあるとrollbackはNG。`Remove -SubscriptionIds`で3件を外すと、rollback・rollback_checkはOK。`Restore`・`Check`もOK|

外した直後は、IDで読み直しても外す前の内容が返ることがありました。ツールは、外した後と戻した後に、10秒ずつ待って6回まで読み直します。ロックの一覧も、外した・戻した直後に数十秒古い内容を返すことがありました。`Check`はIDで読むため影響しません。`Remove`の直後の事前確認で、外したロックがNGに出た場合は、少し待ってから再実行します。
