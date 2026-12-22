# 実行の流れに沿ってコードを読む

[step1_copy.ps1](../step1_copy.ps1)とこの資料を並べ、コードを上から読みます。変数に入る情報と、その使い道を順に説明します。関数の詳しい処理は、リンク先の`DESCRIPTION`で確認できます。

実行方法とCSVの書き方は[README](../README.md)を参照してください。step1の番号付きブロックコメントは、READMEに書かれた5段階と対応しています。

## step1_copy.ps1：旧設定を残して、新しい保存先と送信設定を作る

**[1～5行](../step1_copy.ps1#L1)｜`common.ps1`、`$failures = @()`**

2行目の`$ErrorActionPreference = 'Stop'`で、`common.ps1`を読めなかったときに停止させます。他の実行スクリプトも同じ指定です。

3行目の`.`で`common.ps1`を読み込みます。[環境の指定](../common.ps1#L9)と[CSVの読込み](../common.ps1#L578)が実行され、移行するサブスクリプションの一覧が`$targets`に入ります。CSVの6列を検査し、サブスクリプション名からIDを調べます。ストレージ名があれば、地域略称も取得します。

失敗をためる`$failures`と、作業記録の保存フォルダも作ります。関数の中の処理は、呼び出すまで動きません。

**[11～17行](../step1_copy.ps1#L11)｜`foreach ($target in $targets)`、`Read-MigrationRecord`、`Get-MigrationPlan`**

CSVの1行を`$target`へ取り出し、そのサブスクリプションの作業を始めます。

- `Read-MigrationRecord`で前回の作業記録を読み、`$record`へ入れます。初回は記録がないため`$null`です。[Read-MigrationRecordのDESCRIPTION](../common.ps1#L446)
- `Get-MigrationPlan`で現在の旧設定と作成先を調べます。`$plan.OldSettings`には旧診断設定・旧DCR関連付けのIDと設定値、`Discovery`には新設定の作成先IDと地域が入ります。[Get-MigrationPlanのDESCRIPTION](../common.ps1#L638)

対象サブスクリプションのロック一覧を取得し、各ロックの設定先と移行対象のIDを比べます。たとえば、ストレージアカウントに付いたロックは、そのBlobサービスの診断設定にも効きます。対象にロックがなければ、名前確認に必要な`Microsoft.Storage`の利用登録へ進みます。[Assert-NoMigrationLockのDESCRIPTION](../common.ps1#L1090)

以降のコードで、この調査結果に「Azureへ渡す設定値」を加えます。

**[22～58行](../step1_copy.ps1#L22)｜`$plan.NewSettings += @{`、`$plan.Destinations += @{`**

ポリシーの適用除外（Waiver）を`NewSettings`へ、リソースグループとLog Analyticsを`Destinations`へ追加します。各項目の`Id`は作成先、`Kind`は設定の種類、`Body`はAzureへ送る設定値です。ここでは設定値を組み立てるだけで、Azureへは書き込みません。

適用除外は3つ作ります。先頭2つはポリシー割り当て全体、3つ目は指定した12個の参照IDを除外します。続いて、VM Insights修正用Automationの変数`ExcludedSubscriptionIds`へこのSub IDを入れる設定を`NewSettings`へ加えます。変数は全サブスクリプションで共有するため、`Body`には入れるSub IDだけを持たせます。Log Analyticsの保持期間は90日です。新しい送信設定を作らない指定でも、保存先は作成します。

**[62～123行](../step1_copy.ps1#L62)｜`$storageIds[$storageLocation] = $storageId`、`name = 'log-append-1095'`**

`$storageIds`に、地域とストレージアカウントのIDを組にして入れます。後で診断設定を作るときに、この辞書から同じ地域の送り先を選びます。`LogDestination=Storage`なら、移行先のLog Analytics自身の送り先も必要なため、`$location`のストレージも含みます。

`$storage.SkuName`をアカウントの`sku.name`へ入れます。新設時は同じ地域のZRSを優先し、非対応ならLRSを使います。再実行では記録した冗長性を使います。

`Destinations`には、アカウント本体、Blobのバージョン管理、Defenderの無効化、ログの削除ルールを加えます。削除するのは、最終更新から1,095日を超えたappendBlobです。`LogDestination`が`Storage`でも`Log`でも、このストレージを用意します。`None`・空欄でストレージ名も空欄なら、この処理を飛ばします。

**[127～138行](../step1_copy.ps1#L127)｜`foreach ($tableName in $plan.Discovery.TableNames)`、`totalRetentionInDays = 1095`**

Event・Syslogテーブルを合計1,095日保持にする値を`Destinations`へ追加します。旧DCRの関連付けがなくても、`VmLogDestination`が`None`・空欄でも用意します。既存のLog Analyticsを再利用する場合、`Discovery.TableNames`には未作成のテーブルだけが入ります。

**[141～199行](../step1_copy.ps1#L141)｜`$dcrBody.properties.dataSources`、`foreach ($association in $plan.Discovery.Associations)`**

DCR（データ収集ルール）は、VM・VMSSから集めるログと保存先を指定します。`Discovery.Dcr`があれば、`dataSources`に収集内容、`destinations`に保存先、`dataFlows`にログと送り先の対応を書きます。WindowsイベントとSyslogの収集条件は固定値です。

旧DCRにつながっていたVM・VMSSと、新DCRとの関連付けも作り、`NewSettings`へ入れます。`VmLogDestination=Log`ならCSVのLog Analyticsへ送る設定を作ります。`None`・空欄ならDCRも新しい関連付けも作りません。

**[203～215行](../step1_copy.ps1#L203)｜`$reusedParents`、`$destination.Reuse = $true`**

`Discovery.ReusedDestinations`には、作業前から存在し、IDと地域が一致する保存先が入っています。その親リソースには`Reuse=true`を付け、`Body`を地域だけにします。後の作成処理では、存在と地域を確認して書き込みを省きます。

既存ストレージの子設定と、既存Log Analyticsの作成済みEvent・Syslogテーブルは、一覧から外して変更しません。未作成のテーブルだけを残します。このスクリプトが前回作成した保存先は再利用扱いにせず、引き続き作成時の設定値で確認します。

**[220～272行](../step1_copy.ps1#L220)｜`$diagnosticBody = @{`、`$storageIds[$diagnostic.Location]`**

`OldId`がある対象では、旧診断設定のログとメトリックをコピーします。移行先のLog AnalyticsとDCR自身は`OldId`が空で、`allLogs`だけを有効にする設定値を作ります。Log AnalyticsはAzureが返す無効の`audit`も指定します。DCRは`audit`に対応しないため指定しません。どちらも`AllMetrics`は無効です。

`Storage`なら同じ地域のストレージID、`Log`なら移行先のLog AnalyticsのIDを指定します。後者では、Log Analytics自身もDCR自身も新しいLog Analyticsへ送信します。旧設定からコピーする場合は格納方式も引き継ぎます。どちらも`NewSettings`へ加えるため、後の確認と切り戻しの対象になります。

`LogDestination`が`None`・空欄なら、`Discovery.Diagnostics`は空です。新しい診断設定は作りません。

**[276～303行](../step1_copy.ps1#L276)｜`$setting.Before =`、`$plan.Remove('Discovery')`**

適用除外・Automationの除外一覧・DCR・関連付けの現在値を、切り戻し用の`Before`へ入れます。まだ存在しなければ`$null`です。再実行しても最初の値を残します。除外一覧は、作業前からこのSub IDが一覧にあればSub ID、なければ`$null`です。[Get-ExcludedIdsのDESCRIPTION](../common.ps1#L538)

変更前の値があれば、DCRのタグや関連付けの説明など、今回変更しない項目を新設定にも残します。作成先を決めるために使った`Discovery`は、計画から外します。

**[309～349行](../step1_copy.ps1#L309)｜`$recordChanged = -not $record`、`[IO.File]::WriteAllText`**

前回の記録と、今回調べたID・設定値を比べます。記録した旧設定が消えた、または値が変わった場合は、そのサブスクリプションの作業を止めます。ただし、旧設定を付けたリソースごと削除された旧設定は比べません。[Test-RemovedResourceのDESCRIPTION](../common.ps1#L486)同じIDに作成する設定値が前回と違う場合も止め、新しく見つかったIDだけを追記します。初回は`$plan`をそのまま記録にします。

JSONを一時ファイルに書き終えてから、作業記録のファイルと置き換えます。書込みに失敗しても前回の記録を残すためです。保存後に適用除外や保存先の変更へ進みます。

**[355～386行](../step1_copy.ps1#L355)｜`$resources = @($record.NewSettings`、`$providersReady`**

`$resources`へ、適用除外、Automationの除外一覧、保存先と保持期間、DCRと関連付けの順に設定を並べます。適用除外3件の作成と除外一覧への追加を照合してから保存先へ進みます。除外一覧は、このSub IDがなければ配列の末尾へ追加し、読み直して確認します。[Set-ExcludedIdsのDESCRIPTION](../common.ps1#L554)新診断設定は、この一覧の処理後に作成します。

保存先とDCRに必要なサービスの登録状態を確認します。Storage以外の未登録サービスは、この段階で登録して完了を待ちます。`$providersReady`は、同じサブスクリプションでこの確認を繰り返さないための印です。

**[387～419行](../step1_copy.ps1#L387)｜`$currentBody = Get-WritableBody`、`$matched = Test-Configuration`**

`Reuse=true`なら存在と地域だけを確認し、書き込まず次へ進みます。それ以外は、Azureの現在値を作業記録の`Body`と比べます。同じなら`continue`で次へ進みます。今回作成したリソースグループは存在を、テーブルは日数とテーブル単位での保持期間指定を確認します。

通信は[Invoke-ArmRequestのDESCRIPTION](../common.ps1#L124)、Azureの応答から比較する項目を取り出す処理は[Get-WritableBodyのDESCRIPTION](../common.ps1#L358)、値の比較は[Test-ConfigurationのDESCRIPTION](../common.ps1#L271)を参照します。

更新が必要なら、`Body`をコピーして`$body`へ入れます。送信するコピーを加工し、作業記録の値は変えません。

**[423～459行](../step1_copy.ps1#L423)｜`$body.properties.networkAcls =`、`$method = 'Patch'`**

このスクリプトが作成した保存先を再実行で補修する際は、IP・VNetの許可規則やLog Analyticsの他の`features`を残します。ストレージの冗長性が記録と違えば、変更せず停止します。ログ削除ルールは`log-append-1095`だけを入れ替え、他のルールは残します。

今回作成したLog Analyticsやテーブルを再実行で補修するときは、変更項目だけを`PATCH`で送ります。テーブルの列定義を残すためです。作業前からある再利用先は変更しません。

**[462～495行](../step1_copy.ps1#L462)｜`while ($true)`、`-Method $method -Body $body`**

設定値を`PUT`または`PATCH`で送り、Azureから読み直して作業記録の値と比べます。Event・Syslogテーブルの反映待ちでDCRを作れない場合は、10秒待って再送します。

このループが待つのは、その反映遅れだけです。他の失敗は外側の`catch`へ渡し、そのサブスクリプションの残りの処理を止めます。ただし、関連付けを作れず、移行元のリソースが削除されていた場合は、`$removed`を立てて作らずに次へ進みます。

**[501～548行](../step1_copy.ps1#L501)｜`$diagnostics | ForEach-Object -Parallel`、`return $result`**

保存先を作成した後、新診断設定を最大5件同時に作ります。同じID・設定値なら作成を省き、設定がなければ作って読み直します。同名で値が異なる設定は変更せず、失敗として扱います。作成に失敗し、移行元のリソースが削除されていた場合は、作らずに次へ進みます。

並列処理へは共通ファイルと認証情報を渡します。結果を`$copied`へ集め、失敗したID・理由・作成したい設定値を`$failures`へ加えます。

**[550～572行](../step1_copy.ps1#L550)｜`$failurePath = Join-Path $PSScriptRoot`、`Export-Csv`**

調査や記録の保存で止まった理由も`$failures`へ加えます。失敗があれば`copy_failures.csv`へ出してエラーで終了し、すべて成功すれば前回の失敗CSVを削除します。

このスクリプトでは旧診断設定と旧DCR関連付けを削除しません。次のstep2で、新しい設定が作業記録どおりかを確認します。

## step2_verify.ps1：作業記録どおりに設定できたか確かめる

**[1～20行](../step2_verify.ps1#L1)｜`Read-MigrationRecord`、`-OnlyOldSettings`**

`common.ps1`を読み、CSVの各サブスクリプションの作業記録を取得します。記録がなければNGです。続いて現在の旧診断設定・旧DCR関連付けを調べ、`$currentPlan`へ入れます。

`-OnlyOldSettings`は、作成前の検査や利用登録をせず、旧設定だけを調べる指定です。[Get-MigrationPlanのDESCRIPTION](../common.ps1#L638)

**[26～41行](../step2_verify.ps1#L26)｜`foreach ($current in $currentPlan.OldSettings)`**

現在の旧設定を、作業記録のID・設定値と比べます。記録にない設定や、値が変わった設定があればNGです。step3から呼ばれたときは、削除が残っている旧設定のロックも調べます。削除済みの旧設定は、再実行の妨げになりません。

**[46～88行](../step2_verify.ps1#L46)｜`@($record.Destinations) + @($record.NewSettings)`**

作業記録にある保存先と新設定をAzureから取得し、`Body`と比べます。Automationの除外一覧は配列を取り出し、記録したSub IDが含まれるかを比べます。再利用する保存先の`Body`は地域だけなので、既存の保持期間やセキュリティ設定は比較しません。移行元のリソースが削除され、新設定もなければ、「リソースが削除されたため対象外」としてOKにします。結果は`$results`へ入れ、NGがあっても残りを確認します。NGの結果には、手動で設定するときに使う作成値も残します。

**[89～114行](../step2_verify.ps1#L89)｜`$records += $record`、`if ($PassThru)`**

すべての結果を`verify_results.csv`へ出し、NGがあればエラーで終了します。`-PassThru`を付けた場合は、全件OKのときだけ作業記録を返します。step3はこの記録を受け取って削除します。step2はAzureの設定を変更しません。

## step3_delete.ps1：旧診断設定と旧DCR関連付けを削除する

**[8～23行](../step3_delete.ps1#L8)｜`$records = @(& (Join-Path`、`-PassThru`**

step2が全件OKの場合だけ、作業記録を`$records`へ受け取って削除へ進みます。削除側でも`common.ps1`から設定値と関数を読み、`-SkipCsv`でCSVの再読込みは省きます。

外側の`$kind`が削除順を決めています。全サブスクリプションの旧DCR関連付けを削除した後で、全サブスクリプションの旧診断設定を削除します。

**[26～56行](../step3_delete.ps1#L26)｜`$current = Invoke-ArmRequest`、`$newId = ''`**

削除直前に旧設定を読み直し、作業記録と値が違えば停止します。送信を続ける指定なら、旧設定が付いているリソースのIDから新設定のIDを作り、その設定値も確認します。

`None`・空欄は送信を終了する指定です。新設定の存在は確認せず、旧設定を削除します。

**[57～79行](../step3_delete.ps1#L57)｜`-Method Delete`、`catch`**

旧設定を`DELETE`します。失敗した場合はID・理由・元の設定値を`delete_failures.csv`へ出し、そのサブスクリプションの残りの削除を止めます。他のサブスクリプションは順次処理を続け、全対象の処理後にエラーで終了します。保存先・保存済みログ・新設定・適用除外・Automationの除外一覧は残します。全件の削除に成功した場合は、前回の失敗CSVを削除します。

## step4_final_check.ps1：移行後の設定全体を確かめる

**[1～26行](../step4_final_check.ps1#L1)｜`$targets`、`Read-MigrationRecord`**

`common.ps1`から設定値・関数・CSVの対象一覧を読みます。サブスクリプションごとに記録を取得し、環境とCSVが保存時と同じか確認します。使える記録がなければNGを残し、次のサブスクリプションへ進みます。[Read-MigrationRecordのDESCRIPTION](../common.ps1#L446)

**[29～53行](../step4_final_check.ps1#L29)｜`$currentPlan`、`-notin $record.OldSettings.Id`**

旧ワークスペース宛ての診断設定と旧DCR関連付けを探し直します。記録にないIDが見つかったら、移行後に残っている旧送信としてNGにします。調査に失敗した場合もNGを残し、そのサブスクリプションの次の確認は続けます。[Get-MigrationPlanのDESCRIPTION](../common.ps1#L638)

**[55～105行](../step4_final_check.ps1#L55)｜`$isOldSetting`、`Test-Configuration`**

旧設定と、保存先・新送信設定・適用除外・Automationの除外一覧の現在値をAzureから読みます。`$isOldSetting`は、そのIDが旧設定の一覧にあるかを表します。旧設定は存在すればNGです。移行元のリソースが削除され、新設定もなければ対象外としてOKです。新設RGは存在だけ、再利用した保存先は存在と地域、それ以外は`Body`の設定値を確認します。[Test-ConfigurationのDESCRIPTION](../common.ps1#L271)

1件の取得失敗や不一致でループを止めず、`$result`と`$reason`へ結果を入れます。`$expectedText`には、旧設定なら「存在しない」、それ以外なら予定の設定値を入れ、CSVの1行にします。

**[108～116行](../step4_final_check.ps1#L108)｜`Export-Csv`、`$results.Result -contains 'NG'`**

全件の結果を`final_check_results.csv`へ保存します。NGが1件でもあればエラーで終了します。Azureと作業記録は変更しないため、問題を直した後も同じ入力で確認できます。

## 必要時：rollback.ps1で切り戻す

**[1～50行](../rollback.ps1#L1)｜`$PSBoundParameters.ContainsKey`、`Read-MigrationRecord`**

先頭でエラー時の停止を指定します。`common.ps1`を読めなければ、サブスクリプションの処理へ進みません。

`records/<環境>/`のJSONから、切り戻すサブスクリプションを選びます。`-SubscriptionIds`を省略すると全件、指定するとそのIDの記録だけを使います。指定IDが空・重複・記録にない場合は、対象を選ぶ段階で止めます。CSVは読みません。[Read-MigrationRecordのDESCRIPTION](../common.ps1#L446)

記録を1件ずつ読み、ファイル名のSub IDや、今回指定した環境と一致するか確認します。設定IDも、そのSubに属するものだけを許可します。Automationの除外一覧だけは管理用サブスクリプションにあるため許可します。読めない記録や不一致は`$failures`へ入れ、そのSubを処理対象から外します。

**[58～94行](../rollback.ps1#L58)｜`$matchesBody`、`$matchesBefore`**

旧設定の`Body`は削除前の値です。新設定では、`Body`が今回の作成値、`Before`が作業開始前の値です。現在値が`Body`・`Before`のどちらとも違う、またはAzureから取得できない場合は、そのSubを`$failedSubscriptions`へ入れます。このSubは変更せず、ほかのSubの確認と切り戻しを続けます。設定が消えている場合は許可します。

復元・削除が残っている設定にロックがあれば、そのSubを保留します。すでに元の状態に戻った設定は、ロック確認の対象から外します。今回作成したDCR本体と、元からあった適用除外は切り戻しでも残します。

**[100～186行](../rollback.ps1#L100)｜`foreach ($phase in @('Old', 'New'))`、`$expectedBody = $setting.Body`**

`$phase`はOld→Newの順です。確認できたSubの旧DCR関連付け・旧診断設定を`Body`で復元してから、新設定を`Before`へ戻します。失敗したSubは`$failedSubscriptions`へ入れて残りを止め、ほかのSubは続けます。旧設定の復元で失敗したSubは、新設定の削除へ進みません。

すでに戻っている設定は変更しません。戻す値があれば`PUT`し、元は設定がなかった場合は`DELETE`します。戻せず、移行元のリソースが削除されていた場合は、戻す先がないため飛ばします。Automationの除外一覧は、作業前になかったこのSub IDだけを配列から外し、ほかのIDと並び順は残します。今回作成したDCR本体、元からある適用除外、保存先は残します。

**[188～204行](../rollback.ps1#L188)｜`catch`、`Remove-Item $failurePath`**

記録の読込み・現在値の確認・復元で起きた失敗は、Subごとに`$failures`へ集めます。ほかのSubの処理を終えてから`rollback_failures.csv`へ保存し、未完了があることをエラーで通知します。原因を解消し、`-SubscriptionIds`で失敗したSubだけを指定すると、同じ記録から残りを戻せます。すでに戻っている設定は変更せず、すべて成功した場合は前回の失敗CSVを削除します。

## 切り戻し後：rollback_check.ps1で確認する

**[1～44行](../rollback_check.ps1#L1)｜`Read-MigrationRecord`、`continue`**

切り戻しと同じく、CSVではなく作業記録のJSONを読みます。`-SubscriptionIds`を付けると、切り戻したSubだけを確認できます。記録を読めないSubはNGを残し、ほかのSubの確認を続けます。

**[46～96行](../rollback_check.ps1#L46)｜`$expectedBody`、`Test-Configuration $current $expectedBody -Exact`**

旧設定は`Body`、新設定は`Before`と比べます。比べ方は切り戻しと同じで、`Get-WritableBody`で書き込める項目だけを取り出し、完全一致を確かめます。`Before`が`$null`なら、設定が消えていればOKです。除外一覧は、このSub IDが一覧にあるかどうかが作業前と同じかを確かめます。今回作成したDCR本体と元からある適用除外は、切り戻しでも残すため比べません。戻す先のリソースが削除されていれば対象外にします。[Test-RemovedResourceのDESCRIPTION](../common.ps1#L486)

**[98～106行](../rollback_check.ps1#L98)｜`Export-Csv`、`$results.Result -contains 'NG'`**

結果を`rollback_check_results.csv`へ出し、NGがあればエラーで終了します。Azureと作業記録は変更しません。

## 任意：precheck.ps1で事前確認する

**[1～18行](../precheck.ps1#L1)｜`Get-MigrationPlan -Target $target`**

CSVに書いたサブスクリプションごとに、状態が`Enabled`か確認し、旧設定と新設定の作成先を調べます。キャンセル済みなどはNGです。移行元のLog AnalyticsとAutomationの除外一覧の変数が見つからない場合も、設定値の誤りとしてNGです。ユーザーのトークンに、AzureのMFA必須化で必要なMFAがない場合もNGです。名前確認に必要な`Microsoft.Storage`が未登録なら登録して待ちます。既存の保存先は地域が一致すれば利用できます。ただし作業記録を渡さないため、同名の新診断設定があれば、今回作成したものでもNGにします。作業の再開にはstep1を使います。[Get-MigrationPlanのDESCRIPTION](../common.ps1#L638)

**[20～35行](../precheck.ps1#L20)｜`catch`、`$results | Export-Csv`**

調べられなかったサブスクリプションも理由付きでNGにし、`precheck_results.csv`へ出します。NGでも利用登録は解除しません。保存先・送信設定の作成や作業記録の保存はせず、step1は実行時点のAzureを調べ直します。step2・step3・step4・rollbackでは利用登録を行いません。

## 補足：関数の説明とPowerShellの読み方

リポジトリのルートから次を実行すると、関数の説明を表示できます。`-SkipCsv`でCSVやAzureの一覧取得を省き、設定値と関数だけを読み込みます。関数名を変えると、他の関数の説明も表示できます。

```powershell
. .\migration\common.ps1 -SkipCsv
(Get-Help Get-MigrationPlan -Full).Description.Text
```

コードで迷ったときは、次の表を参照してください。

|書き方|読み方|
|---|---|
|`$target`・`$target.SubscriptionId`|変数と、その中の項目。`=`は右の値を左の変数へ入れる|
|`@()`・`@{}`|値を並べた配列・項目名と値を組にした辞書|
|`+=`|今ある一覧へ追加する|
|`foreach`・`if`・`else`|1件ずつ繰り返す・条件を満たすときの処理・満たさないときの処理|
|`continue`・`break`|今の1件を終えて次へ進む・繰り返し全体から抜ける|
|`-eq`・`-ne`・`-in`・`-notin`|等しい・異なる・一覧に含まれる・含まれない|
|`-and`・`-or`・`-not`|両方満たす・どちらか満たす・条件を反転|
|`$null`・`??`|値がない状態・左が`$null`なら右の値を使う。CSVの文字列`None`とは別|
|`\|`・`$_`|左の結果を右へ渡す・処理中の1件|
|先頭の`.`・`&`|別ファイルの変数・関数を今の場所で使えるようにする・別スクリプトを実行する|
|`$using:`|並列処理へ外側の値を渡す|
|`[型]::名前`|その型に用意されている値や処理を使う|
|`try`・`catch`・`throw`|実行する処理・失敗したときの処理・エラーとして処理を止める|

`param(...)`は、受け取る引数を宣言する部分です。`[switch]`は、`-PassThru`のように付けたときに有効になる引数です。二重引用符の中では変数の値が文字列に入ります。変数内の項目を使うときは、`$($target.SubscriptionId)`のように囲みます。
