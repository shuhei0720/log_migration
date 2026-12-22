# ロックがある場合のテストケース

[ロックがある場合の対応案](../tools/locks/LOCK_OPTIONS.md)のツールを、2つのサブスクリプションで確認します。

|テスト|内容|ツール|
|---|---|---|
|ロック解除|基盤側が作業中だけロックを外し、正本の手順で移行する|[作業中だけロックを外す](../tools/locks/LOCK_RELEASE.md)|
|利用者削除|基盤側が事前準備し、利用者がロックを外して既存のログ設定を削除する|[基盤側の事前準備](../tools/owner_prepare/README.md)、[利用者の削除](../tools/owner_cleanup/README.md)|

判定を「未実施」から「OK」「NG」「対象なし」へ変えます。対象なしの場合は理由を残します。`<run>`は総合テストの`$run`、`<環境>`は`common.ps1`の`$environment`です。

## テストケース

|区分|No. / ID|テスト内容|結果|
|---|---|---|---|
|事前準備|準備|2サブスクリプションの移行対象にロックを付け、事前確認でロックを検出することを確認する|未実施|
|ロック解除 正常系|L01|ロックを記録して外し、事前確認がOKになることを確認する|未実施|
||L02|ロックを外した状態で、ログ設定の複製を実行し、複製結果を確認する|未実施|
||L03|ロックを外した状態で、旧設定の削除を実行し、削除結果を確認する|未実施|
||L04|ロックを記録した設定で戻し、戻し忘れがないことと移行結果を確認する|未実施|
||L05|サブスクリプション1だけロックを外して切り戻し、サブスクリプション2のロックに影響がないことを確認する|未実施|
||L06|サブスクリプション2も切り戻し、作業前の旧設定とロックに戻ることを確認する|未実施|
|ロック解除 異常系|LE01|MFAなしでログインした場合に、ロックを外す前に止まることを確認する|未実施|
||LE02|ロックを外すのが途中で止まった場合に、外したままのロックを検出し、再実行で外せることを確認する|未実施|
||LE03|作業中にロックが付け直された場合に、再実行で外し、最初に記録した値で戻せることを確認する|未実施|
||LE04|作業中にロックの場所のリソースが削除された場合に、戻さずにSKIPにすることを確認する|未実施|
||LE05|戻すときに別の値のロックがある場合に、上書きせずにNGにし、もう一方のサブスクリプションは戻せることを確認する|未実施|
||LE06|ロックを戻すのが途中で止まった場合に、再実行で戻せることを確認する|未実施|
|利用者削除 正常系|U01|基盤側の事前準備で、新しい設定を作らずに、適用除外・除外一覧・保存先を作ることを確認する|未実施|
||U02|基盤側と利用者のツールで、削除する旧設定を確認できることを確認する|未実施|
||U03|利用者のツールで、旧設定に効くロックを記録して外せることを確認する|未実施|
||U04|利用者のツールで、Hub宛ての旧設定だけを削除できることを確認する|未実施|
||U05|ロックを戻し、利用者と基盤側の確認がOKになることを確認する|未実施|
||U06|翌日に、旧設定が作り直されていないことを確認する|未実施|
|利用者削除 異常系|UE01|事前準備の前に利用者のツールを実行した場合に、ロックを外す前に止まることを確認する|未実施|
||UE02|作成する名前のLog Analyticsがすでにある場合に、設定を変えずに使うことを確認する|未実施|
||UE03|ロックを外す前に削除を実行した場合に、1件も削除せずに止まることを確認する|未実施|
||UE04|ロックを外すのが途中で止まった（Cloud Shellの切断）場合に、外したままのロックを検出し、再実行で外せることを確認する|未実施|
||UE05|旧設定の削除が途中で止まった場合に、再実行で削除を完了できることを確認する|未実施|
||UE06|戻すときに別の値のロックがある場合に、上書きせずにNGにし、もう一方のサブスクリプションは戻せることを確認する|未実施|

## 事前準備

[総合テスト手順](INTEGRATION_TEST.md)の1・2（入力とテスト用リソース）を済ませ、同じPowerShellセッションで実行します。両Subに旧設定がある状態（移行前、または総合テストのT06の後）から始めます。

利用者削除のテストは、次の条件がそろっている場合に実施します。

- 両Subの名前に環境名（`prod`・`stg`・`dev`。devは`sand`も可）が入っている。
- `owner_cleanup.ps1`の3環境の移行元・旧DCR・割り当てが、`common.ps1`と同じ。
- 利用者役のアカウントは、両Subの共同作成者とユーザーアクセス管理者だけを持つ（Hubの権限なし）。用意できない場合は、Ownerで実行し、U03の「Hubの権限なし」を対象なしにする。

### 作業フォルダを用意する

ツールはリポジトリと同じ構成で`migration/`を読むため、同じ構成で用意します。ロック解除は`lk`、利用者削除は`own`を使います。

```powershell
$tools = @{ lk = 'tools/locks/migration_locks.ps1'; own = 'tools/owner_prepare/prepare_owner_cleanup.ps1' }
foreach ($scenario in 'lk', 'own') {
    $casePath = Join-Path $workRoot $scenario
    $toolPath = Join-Path $casePath (Split-Path $tools[$scenario])
    $null = New-Item (Join-Path $casePath 'migration'), $toolPath -ItemType Directory
    Copy-Item (Join-Path $repo 'migration/*.ps1') (Join-Path $casePath 'migration')
    Copy-Item (Join-Path $repo $tools[$scenario]) $toolPath
    @"
SubscriptionName,ResourceGroup,StorageAccount,WorkspaceName,LogDestination,VmLogDestination
$subscription1,rg-lm-$run-$scenario-a,lm${run}jpe${scenario}a,log-$run-$scenario-a,Log,Log
$subscription2,rg-lm-$run-$scenario-b,lm${run}jpe${scenario}b,log-$run-$scenario-b,Storage,Log
"@ | Set-Content (Join-Path $casePath 'migration/targets.csv') -Encoding utf8
}
```

### ロックを付ける

`<Key Vaultの名前>`と`<NSGの名前>`は、テスト用リソースの名前に置き換えます。`lk-<run>-out`は、移行対象のない空のグループに付け、外さないことを確かめます。

```powershell
$notes = 'log-migration lock test'
az lock create --subscription $subscription1 --resource-group "fx-$run-a" --name "lk-$run-rg" --lock-type CanNotDelete --notes $notes
az lock create --subscription $subscription1 --resource-group "fx-$run-a" --resource '<Key Vaultの名前>' --resource-type Microsoft.KeyVault/vaults --name "lk-$run-kv" --lock-type ReadOnly --notes $notes
az group create --subscription $subscription1 --name "lk-$run-out" --location japaneast
az lock create --subscription $subscription1 --resource-group "lk-$run-out" --name "lk-$run-out" --lock-type CanNotDelete --notes $notes
az lock create --subscription $subscription2 --resource-group "fx-$run-b" --resource '<NSGの名前>' --resource-type Microsoft.Network/networkSecurityGroups --name "lk-$run-nsg" --lock-type CanNotDelete --notes $notes
# LE04で削除するNSG。会社ポリシーで旧診断設定が付いた後に、ロックを付ける。
az network nsg create --subscription $subscription2 --resource-group "fx-$run-b" --name "nsg-lk-$run"
az lock create --subscription $subscription2 --resource-group "fx-$run-b" --resource "nsg-lk-$run" --resource-type Microsoft.Network/networkSecurityGroups --name "lk-$run-skip" --lock-type CanNotDelete --notes $notes
# 作業前のロックを保存する。
foreach ($id in $subscription1, $subscription2) { az lock list --subscription $id -o json > (Join-Path $workRoot "locks_before_$id.json") }
```

`lk`の`precheck.ps1`を実行します。

証跡：準備

|確認項目|合格条件|判定|
|---|---|---|
|作業前のロック|5件（`lk-<run>-rg`・`-kv`・`-out`・`-nsg`・`-skip`）があり、`locks_before_<Sub ID>.json`に保存した|未実施|
|LE04用のNSG|`nsg-lk-<run>`に旧診断設定が付いている|未実施|
|事前確認の結果CSV|ロックの効く旧設定がNG|未実施|

## ロック解除のテスト

次の順に実行します。コマンドは`lk`の`migration/`と`tools/locks/`のものを使います。

1. LE01 → LE02 → L01
2. L02 → LE03 → L03
3. LE04 → LE05 → L04
4. L05（LE06を含む） → L06

### 正常系テスト

#### L01：ロックを記録して外す

LE02で`migration_locks.ps1 -Action Remove`を再実行した後に、`precheck.ps1`を実行する。

証跡：L01

|確認項目|合格条件|判定|
|---|---|---|
|Removeの結果CSV|`migration/generated/locks_remove_<環境>.csv`のResult列がすべてOK|未実施|
|外したロック|`lk-<run>-rg`・`-kv`・`-nsg`・`-skip`がAzureにない|未実施|
|対象外のロック|`lk-<run>-out`が残っている|未実施|
|ロックの記録|`migration/records/<環境>/locks/<Sub ID>.json`に、4件の種類・メモが作業前の値で1件ずつある|未実施|
|事前確認の結果CSV|両SubのResult列がOK|未実施|

#### L02：ロックを外した状態で複製する

`step1_copy.ps1` → `step2_verify.ps1`を実行する。rb1と同じく、Sub1をLog Analytics、Sub2をStorageへ送る。

証跡：L02

|確認項目|合格条件|判定|
|---|---|---|
|step2の結果CSV|Result列がすべてOK|未実施|
|診断設定の複製|各リソースに旧設定と新設定が存在すること|未実施|
|DCRの複製|各VM・VMSSに旧DCRと新DCRからの紐づけがあること|未実施|

#### L03：ロックを外した状態で旧設定を削除する

LE03で`step3_delete.ps1`を再実行した結果を確認する。

証跡：L03

|確認項目|合格条件|判定|
|---|---|---|
|step3の実行結果|再実行後、エラーなく完了する|未実施|
|診断設定の移行確認|各リソースの診断設定が新設定のみ（旧設定がない）となっていること|未実施|
|DCRの移行確認|各VM・VMSSのDCR紐づけが新設定のみ（旧設定がない）となっていること|未実施|

#### L04：ロックを戻して確認する

LE05で`migration_locks.ps1 -Action Restore`を再実行した後に、`migration_locks.ps1 -Action Check` → `step4_final_check.ps1`を実行する。

証跡：L04

|確認項目|合格条件|判定|
|---|---|---|
|戻したロック|`lk-<run>-rg`・`-kv`・`-nsg`の種類・メモが`locks_before_<Sub ID>.json`と同じ|未実施|
|ロックの記録|`locks/`に`<Sub ID>.json`がなく、`locks/restored/`へ移っている|未実施|
|Checkの結果CSV|`locks_check_<環境>.csv`にNGがない|未実施|
|step4のfinal_check_results.csv|Result列がすべてOK|未実施|

#### L05：Sub1だけ切り戻す

先に、targets.csvにないSub IDを`-SubscriptionIds`に指定して、Removeを実行する。その後、`-SubscriptionIds $subscription1`で、Remove → `rollback.ps1` → `rollback_check.ps1` → Restore（LE06） → Checkを実行する。

証跡：L05

|確認項目|合格条件|判定|
|---|---|---|
|対象にないSub ID|ロックを外す前に止まる|未実施|
|Removeの結果CSV|Sub1の行だけで、`lk-<run>-rg`・`-kv`が「外した」|未実施|
|Sub2のロック|`lk-<run>-nsg`が作業中も付いたまま|未実施|
|Sub1の切り戻し|`rollback_check.ps1`がOK。診断設定とVM・VMSSのDCR紐づけが旧設定のみ|未実施|
|Sub1のロック|`lk-<run>-rg`・`-kv`の種類・メモが作業前と同じ。記録が`locks/restored/`へ移っている|未実施|
|Checkの結果CSV|NGがない|未実施|

#### L06：Sub2も切り戻す

`-SubscriptionIds $subscription2`で、L05と同じ順に実行する。

証跡：L06

|確認項目|合格条件|判定|
|---|---|---|
|Removeの結果CSV|Sub2の行だけで、`lk-<run>-nsg`が「外した」|未実施|
|Sub1のロック|`lk-<run>-rg`・`-kv`が作業中も付いたまま|未実施|
|Sub2の切り戻し|`rollback_check.ps1`がOK。削除した`nsg-lk-<run>`で止まらない|未実施|
|ロック|`lk-<run>-skip`以外が`locks_before_<Sub ID>.json`と同じ|未実施|
|Checkの結果CSV|NGがない|未実施|

### 異常系テスト

#### LE01：MFAなしで実行する

MFAなしでログインした状態で、Removeを実行する。その後、MFAありでログインし直す。

証跡：LE01

|確認項目|合格条件|判定|
|---|---|---|
|Removeの結果|両Subが「MFAがトークンにありません」でNGになる|未実施|
|ロック|作業前の5件がすべて残っている|未実施|
|ロックの記録|`locks/`に記録がない|未実施|

#### LE02：ロックを外すのが途中で止まった場合

Removeを実行し、1件以上のロックが外れた後にCtrl+Cで止める。その後、Checkを実行してから、Removeを再実行する。

証跡：LE02

|確認項目|合格条件|判定|
|---|---|---|
|Checkの結果CSV（途中停止後）|外したロックが「外したまま。Restoreで戻す」、まだ外していないロックが「戻っているが記録が残っている…」でNG|未実施|
|Removeの結果CSV（再実行後）|Result列がすべてOK|未実施|

#### LE03：作業中にロックが付け直された場合

L02の後に、`lk-<run>-rg`を別のメモで付け直し（`--notes 'recreated'`）、`step3_delete.ps1`を実行する。Sub1が止まったら、Removeを実行してから、`step3_delete.ps1`を再実行する。

証跡：LE03

|確認項目|合格条件|判定|
|---|---|---|
|step2の結果CSV（付け直し後）|step3の中のstep2で、`verify_results.csv`のSub1が`lk-<run>-rg`のロックでNG。step3は削除の前に止まり、両Subの旧設定が残っている|未実施|
|Removeの結果CSV|`lk-<run>-rg`が「外した。作業中に別の値で付け直されていたため、戻すときは最初に記録した値を使う」|未実施|
|ロックの記録|`lk-<run>-rg`のメモが最初の値のまま|未実施|
|戻したロック（L04）|`lk-<run>-rg`のメモが最初の値に戻っている|未実施|

#### LE04：作業中にロックの場所が削除された場合

L03の後に、`nsg-lk-<run>`を削除する。LE05のRestoreと、L04のstep4で確認する。

証跡：LE04

|確認項目|合格条件|判定|
|---|---|---|
|Restoreの結果CSV|`lk-<run>-skip`が「ロックの場所が作業中に削除されたため、戻さない」でSKIP|未実施|
|step4のfinal_check_results.csv|削除したNSGでNGにならない|未実施|

#### LE05：戻すときに別の値のロックがある場合

LE04の後に、`lk-<run>-nsg`を同じ名前・別のメモで作り、Restore → Checkを実行する。その後、作ったロックを削除して、Restoreを再実行する。

証跡：LE05

|確認項目|合格条件|判定|
|---|---|---|
|Restoreの結果CSV（1回目）|Sub2の`lk-<run>-nsg`が「作業中に別の値のロックが付けられたため、上書きしない…」でNG。Sub1の行はすべてOK|未実施|
|別の値のロック|上書きされず、作ったメモのまま|未実施|
|Checkの結果CSV|Sub2の`lk-<run>-nsg`が「記録と別の値のロックがある…」でNG|未実施|
|ロックの記録（1回目の後）|Sub1は`locks/restored/`へ移り、Sub2は`locks/`に残っている|未実施|
|Restoreの結果CSV（2回目）|Sub2の`lk-<run>-nsg`が「戻した」。NGがない|未実施|

#### LE06：ロックを戻すのが途中で止まった場合

L05のRestoreを実行し、1件目のロックが戻った後にCtrl+Cで止める。その後、Restoreを再実行する。

証跡：LE06

|確認項目|合格条件|判定|
|---|---|---|
|Restoreの結果CSV（再実行後）|Result列がすべてOK。止めた時点で戻っていたロックは「戻し済み」|未実施|
|ロック|同じ名前のロックが1件ずつで、作業前と同じ値|未実施|

## 利用者削除のテスト

次の順に実行します。基盤側は`own`の`tools/owner_prepare/prepare_owner_cleanup.ps1`を使います。利用者のツールは、利用者役でAzure portalにサインインし、PowerShellのCloud Shellへ`owner_cleanup.ps1`だけを置いて実行します（[ツールを置く](../tools/owner_cleanup/README.md#ツールを置く)）。`-SubscriptionIds`には両SubのIDを指定します。

1. 準備 → UE01 → U01（UE02を含む） → U02
2. UE03 → UE04 → U03
3. UE05 → U04
4. UE06 → U05 → 翌日にU06

### 準備

ロック解除のテストに続けて行う場合は、そのロックをそのまま使います（`lk-<run>-skip`は削除済み）。利用者削除のテストだけを行う場合は、[ロックを付ける](#ロックを付ける)のうち、`nsg-lk-<run>`と`lk-<run>-skip`以外を付けます。

UE02のため、Sub2に作成する名前のLog Analyticsを、保持期間30日で先に作ります。地域は`common.ps1`の`$location`と同じにします。

```powershell
az group create --subscription $subscription2 --name "rg-lm-$run-own-b" --location japaneast
az monitor log-analytics workspace create --subscription $subscription2 --resource-group "rg-lm-$run-own-b" --workspace-name "log-$run-own-b" --location japaneast --retention-time 30
```

U04のため、Azure portalで、Sub2の`<NSGの名前>`に診断設定`custom-<run>`を作り、Sub1のテスト用Log Analyticsへ送ります。Hub宛てではないため、削除されないことを確かめます。

### 正常系テスト

#### U01：基盤側で事前準備する

`prepare_owner_cleanup.ps1 -Action Prepare`を実行し、もう一度実行する。

証跡：U01

|確認項目|合格条件|判定|
|---|---|---|
|Prepareの結果CSV|`migration/generated/prepare_owner_prepare_<環境>.csv`のResult列がすべてOK|未実施|
|適用除外|指定の適用除外3件が両Subにあり、期限なし|未実施|
|Automationの除外一覧|変数の配列の末尾に、Sub1・Sub2のIDがある。作業前からあった要素と並び順が残る|未実施|
|保存先|Sub1は[保存先の表](INTEGRATION_TEST_CASES.md#destination-details)がすべてOK。Sub2はStorageの項目がOK（Log AnalyticsはUE02）。recordsは`migration/records/<環境>/prepare/`|未実施|
|新DCR|旧DCRの関連付けがあるSubだけ、`dcr-<run>-own-a`・`dcr-<run>-own-b`がCSVのResourceGroup内にある|未実施|
|新しい設定を作らない|対象リソース・Log Analytics・新DCRにsetByAzurePlatformTeamがなく、VM・VMSSに新DCRの紐づけがない|未実施|
|旧設定とロック|旧診断設定・旧DCRの紐づけと、ロックが作業前のまま|未実施|
|再実行|2回目のResult列がすべてOKで、Azureの値が変わらない|未実施|

#### U02：削除する旧設定を確認する

基盤側で`prepare_owner_cleanup.ps1 -Action Check`、利用者役のCloud Shellで`./owner_cleanup.ps1 -Action Check`を実行する。

証跡：U02

|確認項目|合格条件|判定|
|---|---|---|
|基盤側のCheck|`prepare_owner_check_<環境>.csv`で、両Subの旧設定が「旧設定が残っている」でNG|未実施|
|利用者のCheck|`results/check.csv`で、両Subの旧設定が「旧設定が残っている。Deleteで削除する」でNG。件数と対象が基盤側のCheckと同じ|未実施|
|Hub宛てではない設定|`custom-<run>`が一覧にない|未実施|

#### U03：ロックを外す

UE04でRemoveを再実行した結果を確認する。

証跡：U03

|確認項目|合格条件|判定|
|---|---|---|
|Removeの結果CSV|`results/remove.csv`の再実行後のResult列がすべてOK|未実施|
|外したロック|`lk-<run>-rg`・`-kv`・`-nsg`がAzureにない|未実施|
|対象外のロック|`lk-<run>-out`が残っている|未実施|
|ロックの記録|`records/<Sub ID>.json`に、3件の種類・メモが作業前の値で1件ずつある|未実施|
|Hubの権限なし|利用者役のアカウントで実行できた|未実施|

#### U04：旧設定を削除する

UE05でDeleteを再実行した結果を確認する。

証跡：U04

|確認項目|合格条件|判定|
|---|---|---|
|Deleteの結果CSV|`results/delete.csv`の再実行後のResult列がすべてOK|未実施|
|旧診断設定|両SubにHub宛ての診断設定がない。StorageのBlob・File・Queue・Tableを含む|未実施|
|旧DCRの紐づけ|両SubのVM・VMSSに、HubのDCRへの紐づけがない|未実施|
|Hub宛てではない設定|`custom-<run>`が残っている|未実施|
|削除前の値|`records/<Sub ID>.json`に、削除した旧設定の値がすべて残っている|未実施|
|新しい設定を作らない|setByAzurePlatformTeamと新DCRの紐づけがない|未実施|

#### U05：ロックを戻して確認する

UE06でRestoreを再実行した後に、利用者のCheck、基盤側のCheckを実行する。

証跡：U05

|確認項目|合格条件|判定|
|---|---|---|
|戻したロック|`lk-<run>-rg`・`-kv`・`-nsg`の種類・メモが作業前と同じ|未実施|
|ロックの記録|`records/restored/`へ移っている|未実施|
|利用者のCheck|両Subが「旧設定なし。外したままのロックなし」でOK|未実施|
|基盤側のCheck|両Subが「旧設定なし」でOK|未実施|

#### U06：旧設定が作り直されないことを確認する

U05の翌日に、利用者のCheckを実行する。

証跡：U06

|確認項目|合格条件|判定|
|---|---|---|
|利用者のCheck|両SubがOK（Hub宛ての診断設定・HubのDCRへの紐づけが作り直されていない）|未実施|
|適用除外と除外一覧|U01と同じ値が残っている|未実施|

### 異常系テスト

#### UE01：事前準備の前に実行する

U01の前に、利用者役のCloud ShellでRemove → Deleteを実行する。

証跡：UE01

|確認項目|合格条件|判定|
|---|---|---|
|Remove・Deleteの結果|両Subが「基盤側の事前準備（ポリシーの適用除外）が済んでいません」でNGになる|未実施|
|ロックと旧設定|作業前のまま。`records/`に記録がない|未実施|

#### UE02：作成する名前のLog Analyticsがすでにある場合

準備で作ったSub2のLog Analyticsを、U01で確認する。

証跡：UE02

|確認項目|合格条件|判定|
|---|---|---|
|Prepareの結果CSV|Sub2のLog Analyticsが「作業前からあるため、設定を変えない」でOK|未実施|
|Log Analyticsの設定|保持期間が30日のまま。ほかの設定も作業前のまま|未実施|
|テーブル|作業前からあるEvent・Syslogテーブルは設定が変わらない。なかったテーブルだけ作られている|未実施|

#### UE03：ロックを外す前に削除した場合

U02の後に、Deleteを実行する。

証跡：UE03

|確認項目|合格条件|判定|
|---|---|---|
|Deleteの結果|両Subが「旧設定にロックがあります」でNGになる|未実施|
|旧設定|1件も削除されていない|未実施|

#### UE04：ロックを外すのが途中で止まった場合

Cloud Shellの切断を想定し、Removeを実行して1件以上のロックが外れた後にCtrl+Cで止める。その後、Checkを実行してから、Removeを再実行する（U03）。

証跡：UE04

|確認項目|合格条件|判定|
|---|---|---|
|Checkの結果CSV（途中停止後）|外したロックが「外したまま。Restoreで戻す」、まだ外していないロックが「戻っているが記録が残っている…」でNG|未実施|
|Removeの結果CSV（再実行後）|Result列がすべてOK|未実施|

#### UE05：旧設定の削除が途中で止まった場合

U03の後に、Deleteを実行して途中でCtrl+Cで止める。その後、Checkを実行してから、Deleteを再実行する（U04）。

証跡：UE05

|確認項目|合格条件|判定|
|---|---|---|
|Checkの結果CSV（途中停止後）|旧設定は、削除されずに残っているものだけがNG|未実施|
|Deleteの結果CSV（再実行後）|残っていた旧設定が「削除した」で、Result列がすべてOK|未実施|

#### UE06：戻すときに別の値のロックがある場合

U04の後に、`lk-<run>-nsg`を同じ名前・別のメモで作り、Restore → Checkを実行する。その後、作ったロックを削除して、Restoreを再実行する（U05）。

証跡：UE06

|確認項目|合格条件|判定|
|---|---|---|
|Restoreの結果CSV（1回目）|Sub2の`lk-<run>-nsg`が「作業中に別の値のロックが付けられたため、上書きしない…」でNG。Sub1の行はすべてOK|未実施|
|別の値のロック|上書きされず、作ったメモのまま|未実施|
|Checkの結果CSV|Sub2の`lk-<run>-nsg`が「記録と別の値のロックがある…」でNG|未実施|
|Restoreの結果CSV（2回目）|Sub2の`lk-<run>-nsg`が「戻した」。NGがない|未実施|

## 片付け

1. テスト用のロック（`lk-<run>-rg`・`-kv`・`-nsg`・`-out`）と`lk-<run>-out`グループ、診断設定`custom-<run>`を削除する。
2. 利用者削除のテストで作った適用除外3件を削除し、Automation変数`ExcludedSubscriptionIds`を、総合テストの手順1で保存した値に戻す。
3. [総合テストの片付け](INTEGRATION_TEST.md#6-片付ける)と同じ手順で、`lk`・`own`の保存先とテスト用リソースを片付ける。
