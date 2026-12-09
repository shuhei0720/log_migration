#Requires -Version 7.0
# SubscriptionIdsで戻すサブスクリプションを選ぶ。省略すると、この環境で記録した全サブスクリプションを戻す。
param([string[]]$SubscriptionIds)
$subscriptionFilterProvided = $PSBoundParameters.ContainsKey('SubscriptionIds')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1') -SkipCsv

# ---
# 1. 切り戻すサブスクリプションの作業記録をJSONから読み込む。CSVは使わない。
# 記録のサブスクリプションID・環境・移行元を確認し、読めないSubは保留してほかを続ける。
# ---
$recordFiles = @(Get-ChildItem $recordDirectory -Filter '*.json')
if ($subscriptionFilterProvided) {
    $unknownIds = @($SubscriptionIds | Where-Object { $_ -notin $recordFiles.BaseName })
    # 指定したIDが空・重複・記録にない場合は止める。誤って別のサブスクリプションを戻さないため。
    if ($SubscriptionIds.Count -eq 0 -or $unknownIds.Count -gt 0 -or
        @($SubscriptionIds | Sort-Object -Unique).Count -ne $SubscriptionIds.Count) {
        throw '記録にあるSub IDを重複なく指定してください。'
    }
    $recordFiles = @($recordFiles | Where-Object { $_.BaseName -in $SubscriptionIds })
}
$failurePath = Join-Path $PSScriptRoot 'rollback_failures.csv'
$failures = @()
$records = @(foreach ($file in $recordFiles) {
    $subscriptionId = $file.BaseName
    try {
        $saved = Get-Content $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        if ($saved.Target.SubscriptionId -ne $subscriptionId) {
            throw '記録のSub IDとファイル名が一致しません。'
        }
        $record = Read-MigrationRecord -Target $saved.Target
        # 別SubのIDが混ざった記録では、そのSubの復元・取消を始めない。
        # 除外一覧の変数だけは管理用サブスクリプションにある。今回の環境の変数に、このSub IDを入れた記録だけを許可する。
        foreach ($setting in @($record.OldSettings) + @($record.NewSettings) + @($record.Destinations)) {
            if ($setting.Kind -eq 'ExcludedSubscription') {
                if ($setting.Id -ne $excludedSubscriptionVariableId -or $setting.Body.ExcludedSubscriptionId -ne $subscriptionId) {
                    throw "記録の除外一覧が今回の環境・対象Subと一致しません: $($setting.Id)"
                }
                continue
            }
            if ($setting.Id -notlike "/subscriptions/$subscriptionId/*") {
                throw "記録の設定IDが対象Sub以外です: $($setting.Id)"
            }
        }
        $record
    }
    catch {
        $failures += [pscustomobject]@{
            SubscriptionId = $subscriptionId
            ResourceId = $file.FullName
            Reason = $_.Exception.Message
        }
    }
})
if (-not $records.Count -and -not $failures.Count) {
    throw '切り戻す記録がありません。'
}
$failedSubscriptions = @()
try {
    # ---
    # 2. 切り戻す設定の現在値と、これから復元・取り消しを行う設定のロックを確認する。
    # 保存した設定値（Body）・作業前の値（Before）のどちらとも違えば、そのSubを変更せず保留する。
    # ---
    # 設定がない場合も許可する。今回作成したDCR本体と元からある適用除外は、残すため比較しない。
    foreach ($record in $records) {
        $subscriptionId = $record.Target.SubscriptionId
        $setting = $null
        try {
            $pendingIds = [System.Collections.Generic.List[string]]::new()
            $automationPendingIds = [System.Collections.Generic.List[string]]::new()
            $oldIds = @{}
            foreach ($old in $record.OldSettings) { $oldIds[$old.Id] = $true }
            foreach ($setting in @($record.OldSettings) + @($record.NewSettings)) {
                if ($setting.KeepOnRollback -or ($setting.Kind -eq 'Exemption' -and $setting.Before)) {
                    continue
                }
                # 除外一覧は、変数の配列にこのSub IDがあれば記録のBody、なければ$nullとして、Body（追加後）・Before（作業前）と比べる。
                if ($setting.Kind -eq 'ExcludedSubscription') {
                    $current = if ($setting.Body.ExcludedSubscriptionId -in (Get-ExcludedSubscriptionList -VariableId $setting.Id).Ids) { $setting.Body } else { $null }
                }
                else {
                    $current = Get-WritableBody (Invoke-ArmRequest -Resource $setting -Optional) $setting.Kind
                }
                $matchesBody = Test-Configuration $current $setting.Body -Exact
                $matchesBefore = Test-Configuration $current $setting.Before -Exact
                if ($current -and -not ($matchesBody -or $matchesBefore)) {
                    throw "保存した値と異なる設定です: $($setting.Id)"
                }
                # 旧設定はBody、新設定はBeforeに戻す。完了済みの設定のロックは再実行を妨げない。
                $isOld = $oldIds.ContainsKey($setting.Id)
                if (($isOld -and -not $matchesBody) -or (-not $isOld -and -not $matchesBefore)) {
                    if ($setting.Kind -eq 'ExcludedSubscription') {
                        $automationPendingIds.Add($setting.Id)
                    }
                    else {
                        $pendingIds.Add($setting.Id)
                    }
                }
            }
            $setting = $null
            Assert-NoMigrationLock -LockSubscriptionId $subscriptionId -ResourceIds $pendingIds
            # 管理用サブスクリプションの変数は書き換えるだけなので、読み取り専用ロックを調べる。
            Assert-NoMigrationLock -LockSubscriptionId $automationSubscriptionId -ResourceIds $automationPendingIds -Levels @('ReadOnly')
        }
        catch {
            # このSubは変更せず保留し、ほかのSubの事前確認と切り戻しを続ける。
            $failures += [pscustomobject]@{
                SubscriptionId = $subscriptionId
                ResourceId = $setting.Id
                Reason = $_.Exception.Message
            }
            $failedSubscriptions += $subscriptionId
        }
    }

    # ---
    # 3. 全対象の旧DCR関連付けと旧診断設定を復元してから、新設定を作業前の状態へ戻す。
    # 旧設定の復元に失敗したSubは新設定を残して止め、ほかのSubは続ける。保存先と保存済みログも残す。
    # ---
    foreach ($phase in @('Old', 'New')) {
        $kinds = @('Association', 'Diagnostic')
        if ($phase -eq 'New') {
            $kinds = @('Dcr', 'Association', 'Diagnostic', 'Exemption', 'ExcludedSubscription')
        }
        foreach ($kind in $kinds) {
            foreach ($record in $records) {
                $subscriptionId = $record.Target.SubscriptionId
                if ($subscriptionId -in $failedSubscriptions) {
                    continue
                }
                $setting = $null
                try {
                    $settings = $record.OldSettings
                    if ($phase -eq 'New') {
                        $settings = $record.NewSettings
                    }
                    foreach ($setting in @($settings | Where-Object Kind -eq $kind)) {
                        if ($setting.KeepOnRollback -or ($kind -eq 'Exemption' -and $setting.Before)) {
                            continue
                        }
                        # 旧設定は削除前のBody、新設定は作業前のBeforeへ戻す。すでに同じ値なら変更しない。
                        $expectedBody = $setting.Body
                        if ($phase -eq 'New') {
                            $expectedBody = $setting.Before
                        }
                        if ($kind -eq 'ExcludedSubscription') {
                            $current = if ($setting.Body.ExcludedSubscriptionId -in (Get-ExcludedSubscriptionList -VariableId $setting.Id).Ids) { $setting.Body } else { $null }
                        }
                        else {
                            $current = Get-WritableBody (Invoke-ArmRequest -Resource $setting -Optional) $kind
                        }
                        if (Test-Configuration $current $expectedBody -Exact) {
                            continue
                        }
                        # 旧設定が別の値に変わっていたら止める。新設定も、今回作成した値と同じ場合だけ戻す。
                        if ($current -and ($phase -eq 'Old' -or
                            -not (Test-Configuration $current $setting.Body -Exact))) {
                            throw "切り戻し直前に設定が変わっています: $($setting.Id)"
                        }
                        # 除外一覧は、作業前に入っていなかったこのSub IDだけを外す。ほかのSub IDと並び順は残す。
                        if ($kind -eq 'ExcludedSubscription') {
                            Set-ExcludedSubscriptionList -Setting $setting -Expected $expectedBody
                            continue
                        }
                        # 診断設定が上限5件に達していたら、ほかの設定を消さずに止める。旧設定を追加できないため。
                        if ($kind -eq 'Diagnostic' -and $expectedBody -and -not $current) {
                            $listId = $setting.Id -replace '/diagnosticSettings/[^/]+$', '/diagnosticSettings'
                            $existing = Invoke-ArmRequest -ResourceId $listId -ApiVersion $apiVersions.Diagnostic
                            if (@($existing.value).Count -ge 5) {
                                throw "旧設定を戻す空きがありません: $($setting.Id)"
                            }
                        }
                        # 作業開始前に存在しなかった新設定は削除する。もともとあった設定は、記録した値で作成・更新する。
                        # Azureから読み直して戻すはずの値と比べ、違っていればこのSubの残りの切り戻しを止める。
                        if ($null -eq $expectedBody) {
                            $null = Invoke-ArmRequest -Resource $setting -Method Delete
                        }
                        else {
                            $null = Invoke-ArmRequest -Resource $setting -Method Put -Body $expectedBody
                        }
                        $current = Invoke-ArmRequest -Resource $setting -Optional -Wait
                        $current = Get-WritableBody $current $kind
                        if (-not (Test-Configuration $current $expectedBody -Exact)) {
                            throw "復元後の値を確認できません: $($setting.Id)"
                        }
                    }
                }
                catch {
                    # このSubの残りの復元と新設定の処理を止め、ほかのSubへ進む。
                    $failures += [pscustomobject]@{
                        SubscriptionId = $subscriptionId
                        ResourceId = $setting.Id
                        Reason = $_.Exception.Message
                    }
                    $failedSubscriptions += $subscriptionId
                }
            }
        }
    }
}
catch {
    # 復元を止めたサブスクリプション・設定ID・理由をrollback_failures.csvへ保存する。
    [pscustomobject]@{
        SubscriptionId = $subscriptionId
        ResourceId = $setting.Id
        Reason = $_.Exception.Message
    } | Export-Csv $failurePath -Encoding utf8BOM
    throw
}
if ($failures.Count) {
    $failures | Export-Csv $failurePath -Encoding utf8BOM
    throw "未完了のSubがあります。$failurePath を確認して再実行してください。"
}
if (Test-Path $failurePath) {
    Remove-Item $failurePath
}
Write-Host '切り戻しが完了しました。保存先と保存済みログは残しています。'
