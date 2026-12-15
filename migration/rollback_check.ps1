#Requires -Version 7.0
# SubscriptionIdsで確認するサブスクリプションを選ぶ。省略すると、この環境で記録した全サブスクリプションを確認する。
param([string[]]$SubscriptionIds)
$subscriptionFilterProvided = $PSBoundParameters.ContainsKey('SubscriptionIds')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1') -SkipCsv
$results = @()

# ---
# 1. 確認するサブスクリプションの作業記録をJSONから読み込む。CSVは使わない。
# 記録を使えないSubはNGを残し、ほかのSubの確認を続ける。
# ---
$recordFiles = @(Get-ChildItem $recordDirectory -Filter '*.json')
if ($subscriptionFilterProvided) {
    $unknownIds = @($SubscriptionIds | Where-Object { $_ -notin $recordFiles.BaseName })
    # 指定したIDが空・重複・記録にない場合は止める。切り戻しと同じ範囲を確認するため。
    if ($SubscriptionIds.Count -eq 0 -or $unknownIds.Count -gt 0 -or
        @($SubscriptionIds | Sort-Object -Unique).Count -ne $SubscriptionIds.Count) {
        throw '記録にあるSub IDを重複なく指定してください。'
    }
    $recordFiles = @($recordFiles | Where-Object { $_.BaseName -in $SubscriptionIds })
}
if (-not $recordFiles.Count) {
    throw '確認する記録がありません。'
}
foreach ($file in $recordFiles) {
    $subscriptionId = $file.BaseName
    try {
        $saved = Get-Content $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        if ($saved.Target.SubscriptionId -ne $subscriptionId) {
            throw '記録のSub IDとファイル名が一致しません。'
        }
        $record = Read-MigrationRecord -Target $saved.Target
    }
    catch {
        $results += [pscustomobject]@{
            SubscriptionId = $subscriptionId
            ResourceId = $file.FullName
            Result = 'NG'
            Reason = $_.Exception.Message
            Expected = ''
        }
        continue
    }

    # ---
    # 2. 旧設定が記録した値で戻り、新設定が作業前の状態に戻ったかを1件ずつ確認する。
    # 切り戻しで残す設定（今回作成したDCR本体・元からある適用除外）は比較しない。保存先も残すため確認しない。
    # ---
    $oldIds = @{}
    foreach ($old in $record.OldSettings) {
        $oldIds[$old.Id] = $true
    }
    foreach ($setting in @($record.OldSettings) + @($record.NewSettings)) {
        $isOld = $oldIds.ContainsKey($setting.Id)
        $expectedBody = if ($isOld) { $setting.Body } else { $setting.Before }
        $result = 'OK'
        $reason = if ($isOld) { '旧設定を復元済み' } else { '作業前の状態に戻っている' }
        $expectedText = if ($null -eq $expectedBody) { '存在しない' } else { ConvertTo-Json $expectedBody -Depth 40 -Compress }
        try {
            if ($setting.KeepOnRollback -or ($setting.Kind -eq 'Exemption' -and $setting.Before)) {
                $reason = '切り戻しでも残す設定のため対象外'
                $expectedText = ''
            }
            # 除外一覧は、作業前になかったこのSub IDが外れ、作業前からあったIDは残っているかを確認する。
            elseif ($setting.Kind -eq 'Variable') {
                $listed = $setting.Body -in @(Get-ExcludedIds $setting)
                $expectedText = if ($setting.Before) { "Sub ID $($setting.Body) を含む" } else { "Sub ID $($setting.Body) を含まない" }
                if ($listed -ne [bool]$setting.Before) {
                    throw '除外一覧のSub IDが作業前の状態と異なります。'
                }
            }
            elseif ($setting.Kind -in @('Association', 'Diagnostic', 'Dcr', 'Exemption')) {
                # 切り戻しと同じく、書き込める項目だけを取り出して完全一致で比べる。
                $current = Get-WritableBody (Invoke-ArmRequest -Resource $setting -Optional) $setting.Kind
                if (-not (Test-Configuration $current $expectedBody -Exact)) {
                    # 戻す先のリソースが削除されていれば、切り戻しと同じく対象から外す。
                    if (-not $current -and (Test-RemovedResource $setting $record)) {
                        $reason = 'リソースが削除されたため対象外'
                        $expectedText = ''
                    }
                    elseif ($null -eq $expectedBody) {
                        throw '今回作成した設定が残っています。'
                    }
                    else {
                        throw '設定がないか、作業前の値と異なります。'
                    }
                }
            }
            else {
                $reason = '切り戻しで変更しない設定のため対象外'
                $expectedText = ''
            }
        }
        catch {
            $result = 'NG'
            $reason = $_.Exception.Message
        }
        $results += [pscustomobject]@{
            SubscriptionId = $subscriptionId
            ResourceId = $setting.Id
            Result = $result
            Reason = $reason
            Expected = $expectedText
        }
    }
}

# ---
# 3. 確認結果をCSVへ保存し、NGがあれば未完了として終了する。
# Azureの設定と作業記録は変更しない。切り戻しを再実行した後は、同じ条件で再確認できる。
# ---
$results | Export-Csv (Join-Path $PSScriptRoot 'rollback_check_results.csv') -Encoding utf8BOM
if ($results.Result -contains 'NG') {
    throw '切り戻しが完了していない項目があります。rollback_check_results.csvを確認してください。'
}
Write-Host '切り戻し後の確認が完了しました。rollback_check_results.csvは全件OKです。'
