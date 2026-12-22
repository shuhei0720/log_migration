# 利用者削除のテストケース

[基盤側の事前準備](../migration/owner_prepare/README.md)と[利用者の削除](../migration/owner_cleanup/README.md)のツールを、2つのサブスクリプションで確認する。基盤側が事前準備し、利用者がロックを外して既存のログ設定を削除する。

## テストケース

|区分|No. / ID|テスト内容|結果|
|---|---|---|---|
|事前準備|準備|2サブスクリプションのリソースにロックを付け、作成する名前のLog Analyticsと、Hub宛てではない診断設定を用意する|未実施|
|正常系|U01|基盤側の事前準備で、新しい設定を作らずに、適用除外・除外一覧・保存先を作ることを確認する|未実施|
||U02|基盤側と利用者のツールで、削除する旧設定を確認できることを確認する|未実施|
||U03|利用者のツールで、旧設定に効くロックを記録して外せることを確認する|未実施|
||U04|利用者のツールで、Hub宛ての旧設定だけを削除できることを確認する|未実施|
||U05|ロックを戻し、利用者と基盤側の確認がOKになることを確認する|未実施|
||U06|翌日に、旧設定が作り直されていないことを確認する|未実施|
|異常系|UE01|事前準備の前に利用者のツールを実行した場合に、ロックを外す前に止まることを確認する|未実施|
||UE02|作成する名前のLog Analyticsがすでにある場合に、設定を変えずに使うことを確認する|未実施|
||UE03|ロックを外す前に削除を実行した場合に、1件も削除せずに止まることを確認する|未実施|
||UE04|ロックを外すのが途中で止まった場合に、外したままのロックを検出し、再実行で外せることを確認する|未実施|
||UE05|旧設定の削除が途中で止まった場合に、再実行で削除を完了できることを確認する|未実施|
||UE06|戻すときに別の値のロックがある場合に、上書きせずにNGにし、もう一方のサブスクリプションは戻せることを確認する|未実施|
||UE07|ロックを外した後にCloud Shellが切断されて記録が消えた場合に、ダウンロードした記録をアップロードして続けられることを確認する|未実施|

## 事前準備

### テスト用リソースと設定

テスト用リソースは、[総合テスト手順](INTEGRATION_TEST.md)の1・2で、プリセットのまま作る。両Subに旧設定がある状態から始める。

`common.ps1`と`targets.csv`は、テスト用に固定したものをそのまま使う。

基盤側のツール（`migration/owner_prepare/prepare_owner_cleanup.ps1`）は、リポジトリのルートから実行する。利用者のツールは、利用者役でAzure portalにサインインし、PowerShellのCloud Shellへ`owner_cleanup.ps1`だけを置いて実行する（[ツールを置く](../migration/owner_cleanup/README.md#ツールを置く)）。`-SubscriptionIds`には両SubのIDを指定する。

次の条件がそろっていることを確かめる。

- 両Subの名前に`stg`が入っていて、ほかの環境名（`prod`・`dev`・`sand`）が入っていない。
- `owner_cleanup.ps1`のstgの移行元・旧DCR・割り当てが、`common.ps1`と同じ。
- 利用者役のアカウントは、両Subの共同作成者とユーザーアクセス管理者だけを持つ（Hubの権限なし）。用意できない場合は、Ownerで実行し、U03の「Hubの権限なし」を対象なしにする。

### ロックを付ける

Azure portalで、次のリソースにロックを付ける。メモはすべて`lock test`にする。付けた後に、各ロックの名前・種類・メモを画面で控える。

|ロック名|付ける場所|種類|確かめること|
|---|---|---|---|
|`lk-rg`|Sub1のテスト用リソースグループ（`fx-<run>-a`）|削除|リソースグループのロックを外して戻す|
|`lk-kv`|Sub1のKey Vault|読み取り専用|読み取り専用ロックを外して戻す|
|`lk-disk`|Sub1のVMのOSディスク（`<VM名>-osdisk`）|削除|旧設定のないリソースのロックは外さない|
|`lk-web`|Sub2のWebアプリ|削除|UE06で、同じ名前・別のメモのロックを作る|

### そのほかの準備

- UE02のため、Azure portalで、Sub2に`targets.csv`のResourceGroupのリソースグループと、WorkspaceNameのLog Analyticsを作る。地域は`common.ps1`の`$location`、保持期間は30日にする。
- U04のため、Azure portalで、Sub1のテスト用Log Analyticsの1つに診断設定`custom-test`を作り、もう1つのLog Analyticsへ送る。Hub宛てではないため、削除されないことを確かめる。

証跡：準備

|確認項目|合格条件|判定|
|---|---|---|
|作業前のロック|上の表の4件があり、名前・種類・メモを控えた|未実施|
|作成する名前のLog Analytics|Sub2にあり、保持期間が30日|未実施|
|Hub宛てではない診断設定|`custom-test`がある|未実施|

## 実行順

次の順に実行する。

1. UE01 → U01（UE02を含む） → U02
2. UE03 → UE04 → U03 → UE07
3. UE05 → U04
4. UE06 → U05 → 翌日にU06

## 正常系テスト

### U01：基盤側で事前準備する

`prepare_owner_cleanup.ps1 -Action Prepare`を実行し、もう一度実行する。

証跡：U01

|確認項目|合格条件|判定|
|---|---|---|
|Prepareの結果CSV|`migration/generated/prepare_owner_prepare_stg.csv`のResult列がすべてOK|未実施|
|適用除外|指定の適用除外3件が両Subにあり、期限なし|未実施|
|Automationの除外一覧|変数の配列の末尾に、Sub1・Sub2のIDがある。作業前からあった要素と並び順が残る|未実施|
|保存先|Sub1は[保存先の表](INTEGRATION_TEST_CASES.md#destination-details)がすべてOK。Sub2はストレージの項目がOK（Log AnalyticsはUE02）。recordsは`migration/records/stg/prepare/`|未実施|
|新DCR|旧DCRの関連付けがあるSubだけ、CSVのWorkspaceNameの先頭`log`を`dcr`に変えた名前のDCRが、CSVのResourceGroup内にある|未実施|
|新しい設定を作らない|対象リソース・Log Analytics・新DCRにsetByAzurePlatformTeamがなく、VM・VMSSに新DCRの紐づけがない|未実施|
|旧設定とロック|旧診断設定・旧DCRの紐づけと、ロック4件が作業前のまま|未実施|
|再実行|2回目のResult列がすべてOKで、Azureの値が変わらない|未実施|

### U02：削除する旧設定を確認する

基盤側で`prepare_owner_cleanup.ps1 -Action Check`、利用者役のCloud Shellで`./owner_cleanup.ps1 -Action Check`を実行する。

証跡：U02

|確認項目|合格条件|判定|
|---|---|---|
|基盤側のCheck|`prepare_owner_check_stg.csv`で、両Subの旧設定が「旧設定が残っている」でNG|未実施|
|利用者のCheck|`results/check.csv`で、両Subの旧設定が「旧設定が残っている。Deleteで削除する」でNG。件数と対象が基盤側のCheckと同じ|未実施|
|Hub宛てではない設定|`custom-test`が一覧にない|未実施|

### U03：ロックを外す

UE04でRemoveを再実行した結果を確認する。

証跡：U03

|確認項目|合格条件|判定|
|---|---|---|
|Removeの結果CSV|`results/remove.csv`の再実行後のResult列がすべてOK|未実施|
|外したロック|`lk-rg`・`lk-kv`・`lk-web`がAzureにない|未実施|
|対象外のロック|`lk-disk`が残っている|未実施|
|ロックの記録|`records/<Sub ID>.json`に、3件の種類・メモが作業前の値で1件ずつある|未実施|
|ロックの記録のダウンロード|画面にダウンロードの案内が出て、`owner_cleanup_records.zip`をダウンロードできる|未実施|
|Hubの権限なし|利用者役のアカウントで実行できた|未実施|

### U04：旧設定を削除する

UE05でDeleteを再実行した結果を確認する。

証跡：U04

|確認項目|合格条件|判定|
|---|---|---|
|Deleteの結果CSV|`results/delete.csv`の再実行後のResult列がすべてOK|未実施|
|旧診断設定|両SubにHub宛ての診断設定がない。StorageのBlob・File・Queue・Tableを含む|未実施|
|旧DCRの紐づけ|両SubのVM・VMSSに、HubのDCRへの紐づけがない|未実施|
|Hub宛てではない設定|`custom-test`が残っている|未実施|
|削除前の値|`records/<Sub ID>.json`に、削除した旧設定の値がすべて残っている|未実施|
|新しい設定を作らない|setByAzurePlatformTeamと新DCRの紐づけがない|未実施|

### U05：ロックを戻して確認する

UE06でRestoreを再実行した後に、利用者のCheck、基盤側のCheckを実行する。

証跡：U05

|確認項目|合格条件|判定|
|---|---|---|
|戻したロック|`lk-rg`・`lk-kv`・`lk-web`の種類・メモが作業前と同じ|未実施|
|ロックの記録|`records/restored/`へ移っている|未実施|
|利用者のCheck|両Subが「旧設定なし。外したままのロックなし」でOK|未実施|
|基盤側のCheck|両Subが「旧設定なし」でOK|未実施|

### U06：旧設定が作り直されないことを確認する

U05の翌日に、利用者のCheckを実行する。

証跡：U06

|確認項目|合格条件|判定|
|---|---|---|
|利用者のCheck|両SubがOK（Hub宛ての診断設定・HubのDCRへの紐づけが作り直されていない）|未実施|
|適用除外と除外一覧|U01と同じ値が残っている|未実施|

## 異常系テスト

### UE01：事前準備の前に実行する

U01の前に、利用者役のCloud ShellでRemove → Deleteを実行する。

証跡：UE01

|確認項目|合格条件|判定|
|---|---|---|
|Remove・Deleteの結果|両Subが「基盤側の事前準備（ポリシーの適用除外）が済んでいません」でNGになる|未実施|
|ロックと旧設定|作業前のまま。`records/`に記録がない|未実施|

### UE02：作成する名前のLog Analyticsがすでにある場合

準備でSub2に作ったLog Analyticsを、U01で確認する。

証跡：UE02

|確認項目|合格条件|判定|
|---|---|---|
|Prepareの結果CSV|Sub2のLog Analyticsが「作業前からあるため、設定を変えない」でOK|未実施|
|Log Analyticsの設定|保持期間が30日のまま。ほかの設定も作業前のまま|未実施|
|Event・Syslogテーブル|作業前からあるテーブルは設定が変わらない。なかったテーブルだけ作られている|未実施|

### UE03：ロックを外す前に削除した場合

U02の後に、Deleteを実行する。

証跡：UE03

|確認項目|合格条件|判定|
|---|---|---|
|Deleteの結果|両Subが「旧設定にロックがあります」でNGになる|未実施|
|旧設定|1件も削除されていない|未実施|

### UE04：ロックを外すのが途中で止まった場合

Removeを実行して1件以上のロックが外れた後にCtrl+Cで止める。その後、Checkを実行してから、Removeを再実行する（U03）。

証跡：UE04

|確認項目|合格条件|判定|
|---|---|---|
|Checkの結果CSV（途中停止後）|外したロックが「外したまま。Restoreで戻す」、まだ外していないロックが「戻っているが記録が残っている…」でNG|未実施|
|Removeの結果CSV（再実行後）|Result列がすべてOK|未実施|

### UE05：旧設定の削除が途中で止まった場合

U03の後に、Deleteを実行して途中でCtrl+Cで止める。その後、Checkを実行してから、Deleteを再実行する（U04）。

証跡：UE05

|確認項目|合格条件|判定|
|---|---|---|
|Checkの結果CSV（途中停止後）|旧設定は、削除されずに残っているものだけがNG|未実施|
|Deleteの結果CSV（再実行後）|残っていた旧設定が「削除した」で、Result列がすべてOK|未実施|

### UE06：戻すときに別の値のロックがある場合

U04の後に、Azure portalで`lk-web`を同じ名前・別のメモで作り、Restore → Checkを実行する。その後、作ったロックを削除して、Restoreを再実行する（U05）。

証跡：UE06

|確認項目|合格条件|判定|
|---|---|---|
|Restoreの結果CSV（1回目）|Sub2の`lk-web`が「作業中に別の値のロックが付けられたため、上書きしない…」でNG。Sub1の行はすべてOK|未実施|
|別の値のロック|上書きされず、作ったメモのまま|未実施|
|Checkの結果CSV|Sub2の`lk-web`が「記録と別の値のロックがある…」でNG|未実施|
|Restoreの結果CSV（2回目）|Sub2の`lk-web`が「戻した」。NGがない|未実施|

### UE07：ロックを外した後にCloud Shellが切断された場合

U03の後に、Cloud Shellを再起動してファイルを消す。`owner_cleanup.ps1`と、U03でダウンロードした`owner_cleanup_records.zip`をアップロードし、Checkを実行する。その後、UE05へ進む。

証跡：UE07

|確認項目|合格条件|判定|
|---|---|---|
|再起動後のファイル|`records/`と`owner_cleanup_records.zip`が消えている|未実施|
|Checkの結果CSV（アップロード後）|外した3件のロックが「外したまま。Restoreで戻す」でNG|未実施|
|戻したロック（U05）|`lk-rg`・`lk-kv`・`lk-web`の種類・メモが作業前と同じ。`owner_cleanup_records.zip`が消えている|未実施|

## 片付け

1. 付けたロック（`lk-rg`・`lk-kv`・`lk-disk`・`lk-web`）と、診断設定`custom-test`を削除する。
2. 事前準備で作った適用除外3件を削除し、Automation変数`ExcludedSubscriptionIds`を、総合テストの手順1で保存した値に戻す。
3. [総合テストの片付け](INTEGRATION_TEST.md#6-片付ける)と同じ手順で、`targets.csv`の保存先とテスト用リソースを片付ける。
