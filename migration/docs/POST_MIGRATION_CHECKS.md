# 本番作業後のチェックリスト

旧設定の削除（step3）まで終わった後に使います。移行に使った`common.ps1`・`targets.csv`・`records/`を変えずに、リポジトリのルートからstep4を実行してください。step4は設定を読み取って確認し、Azureの設定は変更しません。

```powershell
pwsh.exe -NoProfile -File .\migration\step4_final_check.ps1
$results = Import-Csv .\migration\final_check_results.csv
$results | Group-Object SubscriptionId, Result | Select-Object Name, Count
```

表示される`Name`は「サブスクリプションID, 判定」、`Count`はその確認件数です。作業対象の一覧と照合し、対象漏れがなく、すべてOKであることを確認します。前回の結果と取り違えないよう、今回のstep4がエラーなく終了したことも確認してください。

以下の判定欄にOK・NGを記入します。設定の照合はstep4が行うため、今回出力された`final_check_results.csv`の該当結果を使って判定します。

|確認項目|合格条件|判定|
|---|---|---|
|対象と確認結果|CSVに指定した全サブスクリプションの結果がある。step4がエラーなく終了し、Result列がすべてOK|未確認|
|旧送信の終了|記録した旧診断設定・旧DCR関連付けが存在しない。探し直した結果も、指定した旧Log Analytics宛ての診断設定と、対象サブスクリプションから旧2本のDCRへの関連付けが0件|未確認|
|新しい診断設定|LogDestinationがStorageなら同じ地域（空欄・globalは東日本）の移行先ストレージ、Logなら移行先Log Analytics宛てに、指定名の診断設定がある。ログ・メトリックは旧設定と同じ。Log宛てではログの格納方式も旧設定と同じ|未確認|
|Log Analytics・DCR自身の診断設定|LogDestinationがStorage・Logなら、移行先Log Analyticsと今回用意したDCRにも指定先の診断設定がある。有効なのはallLogsだけで、メトリックは無効|未確認|
|VM・VMSSの送信先|VmLogDestinationがLogで、旧DCR関連付けがあったVM・VMSSが、今回の新DCRを参照している。新DCRの送信先は移行先Log Analytics|未確認|
|保存先|CSVで指定したRG・Log Analyticsが存在する。ストレージ名を指定した場合は、必要な地域のストレージも存在する。新設分は保持期間・セキュリティ設定などが作業記録の値と一致し、再利用分は存在と地域が一致する|未確認|
|ポリシーの適用除外|対象サブスクリプションに、指定した3割り当てのWaiverがある。最初の2件は全体、3件目は指定した12参照IDを除外し、期限を設定していない|未確認|
|Automationの除外一覧|作業した環境のVM Insights修正用Automationの変数`ExcludedSubscriptionIds`に、対象サブスクリプションのIDがある。値は`["Sub ID","Sub ID"]`の形式で、作業前からあったIDも残っている|未確認|
|作業結果の保管|使用したcommon.ps1・targets.csv・records内の作業記録JSONと、今回のfinal_check_results.csvを保管した|未確認|

`LogDestination`・`VmLogDestination`が`None`・空欄の場合、送信設定については、その側の旧送信が削除されていれば合格です。新しい送信設定は作成対象に含めません。

新設保存先の保持期間は、Log Analytics全体が90日、Event・Syslogが合計1,095日です。ストレージは最終更新から1,095日を超えたappendBlobを削除します。再利用した保存先には、これらの新設時の値を要求しません。詳しい設定値は[移行手順](../README.md)にあります。

NGがあれば、次のコマンドで対象ID・理由・期待する値を確認します。

```powershell
$results | Where-Object Result -ne 'OK' |
    Format-List SubscriptionId, ResourceId, Reason, Expected
```

原因を直してstep4を再実行し、新しく出力されたCSVで判定し直します。対象漏れがなく、全件OKになったら作業完了です。
