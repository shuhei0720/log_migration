# 移行の作業を止めるロックと拒否割り当てを調べる

次の2つのツールは、`migration/targets.csv`のサブスクリプションで、移行の作業を止めるものを調べます。AzureへはGETだけを送り、リソースや設定は変更しません。

|ツール|調べるもの|
|---|---|
|[inspect_locks.ps1](inspect_locks.ps1)|ロックの種類、実行者が外せるか、自動で付け直される手がかり|
|[inspect_deny_assignments.ps1](inspect_deny_assignments.ps1)|移行の操作を実行者に拒否する拒否割り当て|

## 実行する

事前確認と同じく、`migration/common.ps1`の環境・移行元と`targets.csv`を使います。権限と拒否の判定はツールを実行したアカウントで行うため、移行を実行するアカウントでログインします。

```powershell
az login
pwsh.exe -NoProfile -File .\tools\locks\inspect_locks.ps1
pwsh.exe -NoProfile -File .\tools\locks\inspect_deny_assignments.ps1
```

旧設定（旧ワークスペース宛ての診断設定と旧DCRの関連付け）は、step2・step3と同じ方法で集めます。調べる対象は、旧設定、保存先のリソースグループ、新しいLog Analytics、適用除外です。ハブのサブスクリプションにあるAutomationの除外一覧の変数は調べません。

調べられなかったサブスクリプションは警告し、残りのサブスクリプションを調べ続けます。その分は件数に含めません。

## ロック

旧設定・保存先か、その親（リソース・リソースグループ・サブスクリプション）に付いたロックを、`migration/generated/locks_<環境>.csv`に書き出します。

|列|内容|
|---|---|
|`LockId`・`Level`|ロックのIDと種類。`CanNotDelete`は削除ロック、`ReadOnly`は読み取り専用ロック|
|`ScopeType`|ロックの場所。サブスクリプション・リソースグループ・リソース|
|`Blocks`|止められる作業。削除ロックはstep3の旧設定の削除と切り戻しの新設定の削除、読み取り専用ロックはすべての変更|
|`OldSettingCount`|ロックの配下にある旧設定の数|
|`Example`|ロックの影響を受ける対象の例|
|`CanRemove`|実行者がロックの場所で、ロックの削除（`locks/delete`）と作成（`locks/write`）の権限を持つか。拒否割り当ては含まない|
|`Recreate`|自動で付け直される手がかり。下の表を参照|
|`Notes`・`Owners`|ロックのメモと所有者|

|手がかり|調べ方|
|---|---|
|Azure Backup|ロック名が`AzureBackupProtectionLock`。ファイル共有のバックアップでストレージに付く|
|ARM・Bicepのデプロイ|ロックのあるリソースグループ（サブスクリプションのロックはサブスクリプション）のデプロイ履歴に、作成したリソースとしてロックがある|
|ポリシー|ロックを作るポリシー（`deployIfNotExists`で`Microsoft.Authorization/locks`を作る）が、ロックの場所に割り当てられている。適用しない割り当てと除外した範囲は除く|

手がかりがなければ「Azureからは判定できない」と出します。Terraformなどで付けたロックや、デプロイ履歴が消えたロックは判定できないため、担当者に確認します。ポリシーの定義は1件ずつ読むため、最初のサブスクリプションは時間がかかります。

## 拒否割り当て

拒否割り当ては所有者でも外せないため、ロックとは別に調べます。次の操作を、実行者に対して拒否する割り当てを`migration/generated/deny_assignments_<環境>.csv`に書き出します。

|操作先|操作|
|---|---|
|旧設定の診断設定・DCR関連付け|削除（step3）と作成（切り戻し、同じリソースへの新設定）|
|旧設定に効くロック|削除と作成（step3でロックを外して付け直す場合）|
|保存先のリソースグループ|リソースグループ・Log Analytics・テーブル・ストレージ・DCR・診断設定の作成と、DCR・診断設定の削除|
|適用除外|作成と削除|

|`Result`|判定|
|---|---|
|拒否|対象が全員（Everyone）か実行者本人|
|要確認|対象か除外にグループがある。実行者がグループに入っているかは、Azureの権限からは分からない|

除外に実行者本人がいる割り当てと、ほかの人だけが対象の割り当ては出しません。`DeniedActions`は拒否される操作、`Example`は操作先の例です。作成元（デプロイスタック、マネージドアプリケーション、Databricksなど）は`DenyAssignmentName`・`Description`で確認し、作成元の設定で解除を依頼します。
