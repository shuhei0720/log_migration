# テストケース

[実行手順](INTEGRATION_TEST.md)の順に進め、判定を「未実施」から「OK」「NG」「対象なし」へ変えます。対象なしの場合は理由を残します。Planで選ばなかった種類に関する確認は「対象なし」とし、理由に「作成しない種類」と残します。recordsは、使用中のrb1／n01内の`records/<環境>/<Sub ID>.json`です。

診断設定名は`setByAzurePlatformTeam`と表記します。common.ps1の`$newDiagnosticSettingName`を変更した場合は、その名前に読み替えます。`<run>`は手順の`$run`です。

新DCR名は、CSVのWorkspaceNameの先頭`log`を`dcr`へ置き換えた名前です。rb1は`dcr-<run>-rb1-a`（Sub1）・`dcr-<run>-rb1-b`（Sub2）、n01は`dcr-<run>-n01-a`・`dcr-<run>-n01-b`です。旧DCR関連付けが1件以上あり、CSVのVmLogDestinationがLogのSubだけ、新DCR・新関連付けを作成します。旧関連が0件、またはVmLogDestinationがNone・空欄のSubでは、新DCR・新関連付け・DCR自身の新診断設定も0件が正解です。旧関連のないVMSSは未検証と記録します。新DCRが対象にならないSubは、DCR本体・新関連付け・DCR自身の診断設定の行を対象なしとし、その他の診断設定と適用除外は判定します。

DCR自身の診断設定は、Log Analytics自身の診断設定とは別に確認します。診断設定IDは`<新DCRのID>/providers/Microsoft.Insights/diagnosticSettings/setByAzurePlatformTeam`です。CSVのLogDestinationがStorageならDCRと同地域のStorage IDへ、LogならCSVのWorkspaceNameのLog Analytics IDへ送ります。allLogsだけ有効、メトリックは無効で、Logの格納方式はAzureDiagnosticsです。None・空欄ならDCR自身の新診断設定を作りません。

適用除外はrecordsに保存された3つのIDを確認します。名前は`log-migration-<環境>-<割り当てIDの末尾>`です。

Automationの除外一覧は、common.ps1の`AutomationAccountId`にある変数`ExcludedSubscriptionIds`を確認します。値は`["Sub ID","Sub ID"]`の形式です。

<a id="t01"></a>
## T01：移行前に確認する

[実行手順](INTEGRATION_TEST.md#run-t01)

|確認項目|合格条件|判定|
|---|---|---|
|事前確認の結果CSV|両SubのResult列がOK|未実施|
|SQLの作成先|Captureの `run-ledger.json` で `scopes` を開く。SQLサーバー、同じサーバーの `master` と `fixturedb` が1つ目のサブスクリプションにあり、`exists` がすべてtrue。`actualLocation` はPlanの `sqlLocations` に含まれる同じ地域|未実施|
|[移行する旧設定](INTEGRATION_TEST.md#check-targets)|両Subに旧診断が各1件以上あり、一覧の各リソースIDは変更してよい対象。Planで選んだ各種類を一覧と照合した。一覧にない種類は理由を残し、未検証と記録する|未実施|
|子リソースの対象有無|Planで選んだ種類の子リソース（Storageの4子サービス、SQL master、Web・Functions各スロット、Foundry子プロジェクトなど）のIDが一覧にある。非対応・旧設定なし・一覧にない種類は未検証と記録する|未実施|
|作業前の設定の保存|旧DCR2本のID・収集条件・送信先ID、既存の適用除外の名前・対象・期限、Automation変数`ExcludedSubscriptionIds`の値、VNetのアドレス空間・サブネット範囲・委任・NSG・ルートテーブルを画面またはAPIのJSONで保存した|未実施|

<a id="t02"></a>
## T02：旧設定を残して複製する

[実行手順](INTEGRATION_TEST.md#run-t02)。rb1ではSub1をLog Analytics、Sub2をStorageへ送ります。

|確認項目|合格条件|判定|
|---|---|---|
|step2の結果CSV|Result列がすべてOK|未実施|
|[旧診断設定](INTEGRATION_TEST.md#check-old)|記録した各旧設定IDが存在し、ログカテゴリ、ログ・メトリックの有効／無効、送信先ID、格納方式がrecordsの移行前の値と一致する|未実施|
|[旧DCR関連付け](INTEGRATION_TEST.md#check-old)|各VM・VMSSのID、関連付け名、参照先DCR IDがrecordsの移行前の値と一致する|未実施|
|setByAzurePlatformTeam|各対象リソースに存在し、ログカテゴリ、ログ・メトリックの有効／無効は旧診断と一致する。Sub1はCSVのWorkspaceNameのLog Analytics ID、Sub2は同地域のStorage IDへ送る。Log Analyticsの格納方式は旧値、未指定ならAzureDiagnostics|未実施|
|移行先Log AnalyticsのsetByAzurePlatformTeam|CSVのWorkspaceNameのLog Analyticsに存在し、allLogsだけ有効、メトリックは無効。Sub1は自身のID、Sub2は同地域のStorage IDへ送る|未実施|
|DCR自身の診断設定を作る指定|新DCRが対象になるSubでは、CSVのLogDestinationがStorage・Logのときだけ自身のsetByAzurePlatformTeamを作る。None・空欄なら作らず、recordsのNewSettingsにその診断設定IDがない|未実施|
|rb1の新DCR自身のsetByAzurePlatformTeam|`dcr-<run>-rb1-a`・`dcr-<run>-rb1-b`の各DCR ID配下に存在し、allLogsだけ有効、メトリックは無効。Sub1はCSVのLog Analytics IDへAzureDiagnostics形式で、Sub2はDCRと同地域のStorage IDへ送る|未実施|
|rb1の新DCR・関連付け|旧関連があり、CSVのVmLogDestinationがLogのSubでは、上記rb1のDCR IDを各VM・VMSSが参照し、Application・Security・SystemとSyslogをCSVのLog Analytics IDへ送る。同じVM・VMSSへの旧関連が複数あっても、新関連はVM・VMSSごとに1件|未実施|
|保存先と適用除外|[保存先の表](#destination-details)がすべてOK。指定の適用除外3件が存在し期限なし。最初の2件は割り当て全体、3件目は指定12項目が対象|未実施|
|Automationの除外一覧|変数の配列の末尾に、CSVの順でSub1・Sub2のIDがある。作業前からあった要素と並び順が残り、値は`["Sub ID","Sub ID"]`の形式|未実施|

<a id="t03"></a>
## T03：Sub1だけ切り戻す

[実行手順](INTEGRATION_TEST.md#run-t03)

|確認項目|合格条件|判定|
|---|---|---|
|[両Subの旧診断設定](INTEGRATION_TEST.md#check-old)|各旧設定IDが存在し、ログカテゴリ、ログ・メトリックの有効／無効、送信先ID、格納方式がrecordsの移行前の値と一致する|未実施|
|[両Subの旧DCR関連付け](INTEGRATION_TEST.md#check-old)|各VM・VMSSのID、関連付け名、参照先DCR IDがrecordsの移行前の値と一致する|未実施|
|Sub1の診断設定|各対象リソースとCSVのLog Analyticsの診断設定一覧にsetByAzurePlatformTeamが存在しない|未実施|
|Sub1のDCR自身の診断設定|`dcr-<run>-rb1-a`のID配下にsetByAzurePlatformTeamが存在しない。DCR本体は残る|未実施|
|Sub1の新DCR関連付け|VM・VMSSに`dcr-<run>-rb1-a`を参照する関連付けが存在しない|未実施|
|Sub1の新DCR本体|`dcr-<run>-rb1-a`がCSVのResourceGroup内に存在する。今回作成した本体はrecordsのBody、作業前からあった本体はBeforeの内容と一致する|未実施|
|Sub1の適用除外|今回作った指定名の適用除外が存在しない。作業前からあったものは適用先ID・除外ポリシー・期限が作業前に保存した値と一致する|未実施|
|Sub2の診断設定|各対象のsetByAzurePlatformTeamが存在し、ログカテゴリ、ログ・メトリックの有効／無効、送信先ID、格納方式がrecordsの移行後の値と一致する|未実施|
|Sub2のLog Analytics自身の診断設定|setByAzurePlatformTeamが存在し、allLogsだけ有効、メトリックは無効。同地域のStorage IDへ送る|未実施|
|Sub2のDCR自身の診断設定|`dcr-<run>-rb1-b`のID配下にsetByAzurePlatformTeamが存在し、allLogsだけ有効、メトリックは無効。DCRと同地域のStorage IDへ送る|未実施|
|Sub2の新DCRと関連付け|作成した`dcr-<run>-rb1-b`がCSVのResourceGroup内に存在し、そのIDを各VM・VMSSが参照する|未実施|
|Sub2の適用除外|recordsにある3つの適用除外IDが存在し、適用先ID・除外ポリシー・期限がrecordsの移行後の値と一致する|未実施|
|Automationの除外一覧|変数の配列にSub1のIDがなく、Sub2のIDが残る。作業前からあった要素と並び順が残る|未実施|
|両Subの保存先|CSVのResourceGroup内にWorkspaceNameのLog AnalyticsとEvent・Syslogテーブルが存在する。両Subで、recordsに記録された各地域のストレージアカウントが存在する|未実施|

<a id="t04"></a>
## T04：削除前に両Subを切り戻す

[実行手順](INTEGRATION_TEST.md#run-t04)

|確認項目|合格条件|判定|
|---|---|---|
|[旧診断設定](INTEGRATION_TEST.md#check-old)|各旧設定IDが存在し、ログカテゴリ、ログ・メトリックの有効／無効、送信先ID、格納方式がrecordsの移行前の値と一致する|未実施|
|[旧DCR関連付け](INTEGRATION_TEST.md#check-old)|各VM・VMSSのID、関連付け名、参照先DCR IDがrecordsの移行前の値と一致する|未実施|
|追加した診断設定|両Subの各対象リソースとCSVのLog AnalyticsにsetByAzurePlatformTeamが存在しない|未実施|
|rb1のDCR自身の診断設定|`dcr-<run>-rb1-a`・`dcr-<run>-rb1-b`の各DCR ID配下にsetByAzurePlatformTeamが存在しない。DCR本体は残る|未実施|
|追加したDCR関連付け|VM・VMSSに`dcr-<run>-rb1-a`・`dcr-<run>-rb1-b`を参照する関連付けが存在しない|未実施|
|移行先DCR本体|`dcr-<run>-rb1-a`・`dcr-<run>-rb1-b`がCSVのResourceGroup内に存在する。今回作成した本体はrecordsのBody、作業前からあった本体はBeforeの内容と一致する|未実施|
|適用除外|今回作った指定名の適用除外が存在しない。作業前からあったものは適用先ID・除外ポリシー・期限が作業前に保存した値と一致する|未実施|
|Automationの除外一覧|変数の配列の要素と並び順が、作業前に保存した値と一致する|未実施|
|保存先|CSVのResourceGroup内にWorkspaceNameのLog AnalyticsとEvent・Syslogテーブルが存在する。両Subで、recordsに記録された各地域のストレージアカウントが存在する|未実施|

<a id="t05"></a>
## T05：正常に移行し、旧設定を削除する

[実行手順](INTEGRATION_TEST.md#run-t05)。n01ではSub1をStorage、Sub2をLog Analyticsへ送ります。

<a id="t05-precheck"></a>
### 事前確認

|確認項目|合格条件|判定|
|---|---|---|
|事前確認の結果CSVと対象|両SubのResult列がOK。一覧の各リソースIDは変更してよい対象|未実施|

<a id="t05-before"></a>
### 削除前

|確認項目|合格条件|判定|
|---|---|---|
|step2の結果CSV|Result列がすべてOK|未実施|
|[旧診断設定](INTEGRATION_TEST.md#check-old)|各旧設定IDが存在し、ログカテゴリ、ログ・メトリックの有効／無効、送信先ID、格納方式がrecordsの移行前の値と一致する|未実施|
|[旧DCR関連付け](INTEGRATION_TEST.md#check-old)|各VM・VMSSのID、関連付け名、参照先DCR IDがrecordsの移行前の値と一致する|未実施|
|setByAzurePlatformTeam|各対象リソースに存在し、ログカテゴリ、ログ・メトリックの有効／無効は旧診断と一致する。Sub1は同地域のStorage ID、Sub2はCSVのWorkspaceNameのLog Analytics IDへ送る。Log Analyticsの格納方式は旧値、未指定ならAzureDiagnostics|未実施|
|移行先Log AnalyticsのsetByAzurePlatformTeam|CSVのWorkspaceNameのLog Analyticsに存在し、allLogsだけ有効、メトリックは無効。Sub1は同地域のStorage ID、Sub2は自身のIDへ送る|未実施|
|n01の新DCR自身のsetByAzurePlatformTeam|`dcr-<run>-n01-a`・`dcr-<run>-n01-b`の各DCR ID配下に存在し、allLogsだけ有効、メトリックは無効。Sub1はDCRと同地域のStorage ID、Sub2はCSVのLog Analytics IDへAzureDiagnostics形式で送る|未実施|
|n01の新DCR・関連付け|旧関連があり、CSVのVmLogDestinationがLogのSubでは、上記n01のDCR IDを各VM・VMSSが参照し、Application・Security・SystemとSyslogをCSVのLog Analytics IDへ送る。同じVM・VMSSへの関連は1件。旧関連0件、またはVmLogDestinationがNone・空欄のSubは新DCR・新関連も0件|未実施|
|保存先と適用除外|[保存先の表](#destination-details)をもう1枚使い、すべてOK。指定の適用除外3件が存在し期限なし。最初の2件は割り当て全体、3件目は指定12項目が対象|未実施|
|Automationの除外一覧|変数の配列の末尾に、CSVの順でSub1・Sub2のIDがある。作業前からあった要素と並び順が残り、値は`["Sub ID","Sub ID"]`の形式|未実施|

<a id="t05-after"></a>
### 移行後の最終確認

|確認項目|合格条件|判定|
|---|---|---|
|step4のfinal_check_results.csv|Result列がすべてOK|未実施|
|[削除した旧設定](INTEGRATION_TEST.md#check-old)|recordsに記録した旧診断設定IDと旧DCR関連付けIDが、すべて存在しない|未実施|
|記録にない旧送信設定|現在の再調査でも、旧ワークスペース宛ての診断設定と旧2本のDCRへの関連付けが0件|未実施|
|移行後の診断設定・DCR関連付け|各対象とCSVのLog AnalyticsにsetByAzurePlatformTeamが存在する。送信先はSub1が同地域のStorage ID、Sub2がCSVのLog Analytics ID。新DCRを作成したSubでは、旧関連のあったVM・VMSSがその新DCRを参照する|未実施|
|n01のDCR自身の診断設定|`dcr-<run>-n01-a`・`dcr-<run>-n01-b`の各DCR ID配下にsetByAzurePlatformTeamが残り、allLogsだけ有効、メトリックは無効。Sub1はDCRと同地域のStorage ID、Sub2はCSVのLog Analytics IDへAzureDiagnostics形式で送る|未実施|
|保存先と適用除外|新設RGが存在する。その他の新設保存先の設定値と、適用除外3件の適用先・除外対象がrecordsのBodyと一致する。再利用した保存先は存在と地域が一致する|未実施|
|Automationの除外一覧|変数の配列に、Sub1・Sub2のIDが残る|未実施|
|旧DCR本体|指定した2本のIDが存在し、収集条件と送信先IDが作業前に保存した値と一致する|未実施|

<a id="t06"></a>
## T06：削除した旧設定を復元する

[実行手順](INTEGRATION_TEST.md#run-t06)

|確認項目|合格条件|判定|
|---|---|---|
|[旧診断設定](INTEGRATION_TEST.md#check-old)|各旧設定IDが存在し、ログカテゴリ、ログ・メトリックの有効／無効、送信先ID、格納方式がrecordsの移行前の値と一致する|未実施|
|[旧DCR関連付け](INTEGRATION_TEST.md#check-old)|各VM・VMSSのID、関連付け名、参照先DCR IDがrecordsの移行前の値と一致する|未実施|
|追加した診断設定|各対象リソースとCSVのLog Analyticsの診断設定一覧にsetByAzurePlatformTeamが存在しない|未実施|
|n01のDCR自身の診断設定|`dcr-<run>-n01-a`・`dcr-<run>-n01-b`の各DCR ID配下にsetByAzurePlatformTeamが存在しない。DCR本体は残る|未実施|
|追加したDCR関連付け|VM・VMSSに`dcr-<run>-n01-a`・`dcr-<run>-n01-b`を参照する関連付けが存在しない|未実施|
|移行先DCR本体|`dcr-<run>-n01-a`・`dcr-<run>-n01-b`がCSVのResourceGroup内に存在する。今回作成した本体はrecordsのBody、作業前からあった本体はBeforeの内容と一致する|未実施|
|適用除外|今回作った指定名の適用除外が存在しない。作業前からあったものは適用先ID・除外ポリシー・期限が作業前に保存した値と一致する|未実施|
|Automationの除外一覧|変数の配列の要素と並び順が、作業前に保存した値と一致する|未実施|
|保存先と旧DCR本体|CSVのLog AnalyticsとEvent・Syslogが存在する。両Subで、recordsに記録された各地域のストレージアカウントが存在する。旧DCR2本のID・収集条件・送信先IDが作業前に保存した値と一致する|未実施|
|既存VNetとサブネット|アドレス空間・サブネット範囲・委任・NSG・ルートテーブルが作業前に保存した値と一致する|未実施|

<a id="destination-details"></a>
## 保存先の確認

T02とT05の削除前に、それぞれこの表を複写して判定します。[Azure設定の確認方法](INTEGRATION_TEST.md#check-portal)を使います。各SubのCSVにあるResourceGroup内で、WorkspaceNameのLog Analyticsを確認します。StorageはStorageAccountの`jpe`を地域略称へ置き換えた実名で、recordsに保存されたIDが存在することを確認します。

診断ログをLog Analyticsへ送るSubでも、以下のストレージの項目をすべて確認します。

|確認項目|合格条件|判定|
|---|---|---|
|Log Analyticsの地域|common.ps1に指定した作成地域と一致する|未実施|
|Log Analyticsの保持期間|90日|未実施|
|Log Analyticsのパブリック取込|有効|未実施|
|Log Analyticsのパブリッククエリ|有効|未実施|
|Log Analyticsのアクセス権|リソースまたはワークスペースの権限で参照する設定|未実施|
|Event・Syslogの合計保持期間|両方1,095日。既定値の継承ではなく、テーブルへ直接設定|未実施|
|Storageの地域|送信元と同地域。送信元の地域が空欄・globalなら東日本|未実施|
|Storageの冗長性|ZRSを優先し、非対応地域はLRS。recordsの該当Storage IDに保存した冗長性と一致する|未実施|
|Storageの種類|StorageV2|未実施|
|基盤側の暗号化|有効|未実施|
|版単位の不変性サポート|有効|未実施|
|HTTPSの必須化|有効|未実施|
|最低TLSバージョン|TLS 1.2|未実施|
|共有キーの利用|無効|未実施|
|Blobの匿名公開|無効|未実施|
|Storageのパブリックネットワーク|無効|未実施|
|ネットワークの既定規則|拒否|未実施|
|ネットワークの例外|信頼されたAzureサービスを許可|未実施|
|Blobのバージョン管理|有効|未実施|
|Blobの削除ルール|log-append-1095が有効。appendBlobを最終更新から1,095日超で削除|未実施|
|StorageのDefender|無効|未実施|
|Defenderの上位設定の上書き|サブスクリプションの設定より、このStorageの設定を優先|未実施|
