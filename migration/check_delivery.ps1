#Requires -Version 7.0
param([DateTimeOffset]$Since)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1') -SkipCsv

# ---
# 1. step2で確認したサブスクリプションと、受信を調べる時間帯を決める。
# メトリックは1分単位。開始前の受信が混ざらないよう、端数のある最初と最後の1分は除く。
# ---
$reportPath = Join-Path $PSScriptRoot 'delivery_results.csv'
try {
    $verifyFile = Get-Item (Join-Path $PSScriptRoot 'verify_results.csv')
    $verified = @(Import-Csv -LiteralPath $verifyFile.FullName)
    if (-not $verified.Count -or @($verified | Where-Object { $_.Result -ne 'OK' -or -not $_.SubscriptionId }).Count) {
        throw 'step2を実行し、verify_results.csvが全件OKになってから確認してください。'
    }
    $start = $verifyFile.LastWriteTimeUtc
    if ($PSBoundParameters.ContainsKey('Since')) { $start = $Since.UtcDateTime }
    $end = [datetime]::UtcNow
    if ($start -gt $end) { throw '受信確認の開始時刻が未来です。' }
}
catch {
    # 入力で止まったときも、前回のOKが今回の結果として残らないようにする。
    [pscustomobject]@{ SubscriptionId = ''; DestinationId = ''; Result = 'ERROR'; Detail = $_.Exception.Message; FromUtc = ''; UntilUtc = '' } |
        Export-Csv $reportPath -Encoding utf8BOM
    throw
}
$minute = [timespan]::TicksPerMinute
$start = $start.AddTicks(($minute - $start.Ticks % $minute) % $minute)
$end = $end.AddTicks(-($end.Ticks % $minute))
$fromUtc = $start.ToString('yyyy-MM-ddTHH:mm:ssZ')
$untilUtc = if ($end -ge $start) { $end.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '' }

$results = foreach ($group in ($verified | Group-Object SubscriptionId)) {
    # ---
    # 2. 新しい診断設定とDCRから、実際に送信先として指定した保存先だけを集める。
    # 同じ保存先は1回だけ調べる。保存用に作成しただけのストレージやワークスペースは含めない。
    # ---
    $subscriptionId = $group.Name
    $destinations = @{}
    try {
        $recordPath = Join-Path $recordDirectory "$([guid]::Parse($subscriptionId)).json"
        $saved = Get-Content $recordPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        if ($saved.Target.SubscriptionId -ne $subscriptionId) { throw '作業記録のSub IDが一致しません。' }
        $record = Read-MigrationRecord -Target $saved.Target
        $verifiedIds = [Collections.Generic.HashSet[string]]::new([string[]]$group.Group.ResourceId, [StringComparer]::OrdinalIgnoreCase)
        $planned = @($record.Destinations) + @($record.NewSettings)
        if (-not $verifiedIds.SetEquals([string[]]$planned.Id)) {
            throw 'step1の作業記録とstep2で確認した設定の一覧が一致しません。'
        }
        foreach ($setting in $record.NewSettings) {
            $properties = $setting.Body.properties
            if ($setting.Kind -eq 'Diagnostic') {
                if ($properties.storageAccountId) { $destinations[$properties.storageAccountId] = 'Storage' }
                if ($properties.workspaceId) { $destinations[$properties.workspaceId] = 'Workspace' }
            }
            if ($setting.Kind -eq 'Dcr') {
                foreach ($workspace in $properties.destinations.logAnalytics) {
                    $destinations[$workspace.workspaceResourceId] = 'Workspace'
                }
            }
        }
        foreach ($id in $destinations.Keys) {
            if ($id -notlike "/subscriptions/$subscriptionId/*" -or -not $verifiedIds.Contains($id)) {
                throw "step2の確認結果と送信先が一致しません: $id"
            }
        }
    }
    catch {
        [pscustomobject]@{ SubscriptionId = $subscriptionId; DestinationId = ''; Result = 'ERROR'; Detail = $_.Exception.Message }
        continue
    }
    if (-not $destinations.Count) {
        [pscustomobject]@{ SubscriptionId = $subscriptionId; DestinationId = ''; Result = 'SKIP'; Detail = '新しい送信先の指定なし' }
    }

    # ---
    # 3. 受信量が0を超えた保存先をOKとする。値がまだない場合と、APIの取得失敗を区別する。
    # ---
    foreach ($id in ($destinations.Keys | Sort-Object)) {
        $result = 'PENDING'
        $detail = '確認できる1分間がまだ経過していません。'
        try {
            if ($start -lt $end) {
                $metricName = 'Ingress'
                $aggregation = 'Total'
                $unit = 'バイト'
                if ($destinations[$id] -eq 'Workspace') {
                    $metricName = 'Ingestion Volume'
                    $aggregation = 'Count'
                    $unit = '件'
                }
                $url = "https://management.azure.com$id/providers/Microsoft.Insights/metrics?api-version=2023-10-01"
                $url += "&metricnames=$([uri]::EscapeDataString($metricName))&aggregation=$aggregation&interval=FULL&timespan=$fromUtc/$untilUtc"
                $response = Invoke-ArmRequest -ResourceId $url
                $metric = @($response.value | Where-Object { $_.name.value -eq $metricName })
                if ($metric.Count -ne 1 -or $metric[0].timeseries -isnot [array] -or
                    ($metric[0].errorCode -and $metric[0].errorCode -ne 'Success')) {
                    throw "メトリック $metricName を取得できません。$($metric.errorCode) $($metric.errorMessage)"
                }
                $field = $aggregation.ToLowerInvariant()
                $values = foreach ($series in $metric[0].timeseries) {
                    foreach ($point in $series.data) { $point[$field] }
                }
                $sum = ($values | Measure-Object -Sum).Sum
                $detail = "$metricName に正の値がまだありません。"
                if ($sum -gt 0) {
                    $result = 'OK'
                    $detail = "$metricName $sum $unit"
                }
            }
        }
        catch {
            $result = 'ERROR'
            $detail = $_.Exception.Message
        }
        [pscustomobject]@{ SubscriptionId = $subscriptionId; DestinationId = $id; Result = $result; Detail = $detail }
    }
}
$results | Select-Object SubscriptionId, DestinationId, Result, Detail, @{n='FromUtc';e={$fromUtc}}, @{n='UntilUtc';e={$untilUtc}} |
    Export-Csv $reportPath -Encoding utf8BOM
$results | Group-Object Result | Select-Object @{n='Result';e={$_.Name}}, Count | Format-Table -AutoSize
Write-Host "保存先ごとの受信確認結果: $reportPath"
if ($results.Result -contains 'ERROR') { throw '取得エラーの理由をdelivery_results.csvで確認してください。' }
