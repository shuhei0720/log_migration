#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$repository = Join-Path (Split-Path $PSScriptRoot -Parent) 'migration'
$scratch = New-Item (Join-Path ([IO.Path]::GetTempPath()) ('delivery-' + [guid]::NewGuid())) -ItemType Directory
$requests = [Collections.Generic.List[object]]::new()

function Assert-DeliveryTest ($condition, $message) {
    if (-not $condition) { throw "受信確認テストの失敗: $message" }
}

# Azureには接続せず、メトリックのGETだけを受け付ける。集計方法を取り違えると試験結果が変わる。
function az {
    if ($args[0] -ne 'account' -or $args[1] -ne 'get-access-token') { throw "想定外のaz呼び出し: $args" }
    $global:LASTEXITCODE = 0
    '{"accessToken":"offline","expires_on":2200000000}'
}
function Invoke-RestMethod { throw 'テスト外への通信です。' }
function Invoke-WebRequest {
    param([uri]$Uri, $Method, $Headers, $ContentType, $TimeoutSec, [switch]$SkipHttpErrorCheck)
    if ($Method -ne 'Get' -or $Uri.Host -ne 'management.azure.com' -or
        $Uri.AbsolutePath -notlike '*/providers/Microsoft.Insights/metrics') {
        throw "想定外の要求: $Method $Uri"
    }
    $query = [Web.HttpUtility]::ParseQueryString($Uri.Query)
    $requests.Add($query)
    $isStorage = $Uri.AbsolutePath -like '*/Microsoft.Storage/*'
    $name = if ($isStorage) { 'Ingress' } else { 'Ingestion Volume' }
    $aggregation = if ($isStorage) { 'Total' } else { 'Count' }
    Assert-DeliveryTest ($query['metricnames'] -eq $name -and $query['aggregation'] -eq $aggregation) 'メトリックと集計方法'
    $start = [DateTimeOffset]::Parse($query['timespan'].Split('/')[0])
    $point = @{ timeStamp = $start.ToString('o'); total = 100; count = 2 }
    $metric = @{ name = @{ value = $name }; timeseries = @(@{ data = @($point) }) }
    if ($mode -eq 'empty' -and $isStorage) {
        $point.total = $null
    } elseif ($mode -eq 'empty') {
        $metric.timeseries = @()
    } elseif ($mode -eq 'error' -and $Uri.AbsolutePath -like '*/storageAccounts/sttest/*') {
        $metric.errorCode = 'BadRequest'
        $metric.errorMessage = 'offline test error'
    } elseif (-not $isStorage -and $Uri.AbsolutePath -like "*/$first/*") {
        $point.count = 0
    }
    @{ StatusCode = 200; Content = (@{ value = @($metric) } | ConvertTo-Json -Depth 8 -Compress) }
}

try {
    Copy-Item (Join-Path $repository 'check_delivery.ps1'), (Join-Path $repository 'common.ps1') $scratch
    $scriptPath = Join-Path $scratch 'check_delivery.ps1'
    . (Join-Path $scratch 'common.ps1') -SkipCsv
    $null = New-Item $recordDirectory -ItemType Directory -Force
    $first, $second, $third = @(1..3 | ForEach-Object { '00000000-0000-0000-0000-{0:d12}' -f $_ })
    $verified = foreach ($sub in @($first, $second, $third)) {
        $group = "/subscriptions/$sub/resourceGroups/rg-monitor"
        $workspace = "$group/providers/Microsoft.OperationalInsights/workspaces/log-test"
        $storage = "$group/providers/Microsoft.Storage/storageAccounts/sttest"
        $dcr = "$group/providers/Microsoft.Insights/dataCollectionRules/dcr-test"
        $westStorage = "$group/providers/Microsoft.Storage/storageAccounts/sttestjpw"
        $destinations = @(@{ Kind = 'Group'; Id = $group }, @{ Kind = 'Storage'; Id = $storage }, @{ Kind = 'Workspace'; Id = $workspace })
        $settings = @()
        if ($sub -eq $first) {
            $destinations += @{ Kind = 'Storage'; Id = $westStorage }
            foreach ($site in @('a', 'b', 'west')) {
                $archive = if ($site -eq 'west') { $westStorage } else { $storage }
                $settings += @{ Id = "$group/providers/Microsoft.Web/sites/$site/providers/Microsoft.Insights/diagnosticSettings/new"
                    Kind = 'Diagnostic'; Body = @{ properties = @{ storageAccountId = $archive } } }
            }
            $settings += @{ Id = $dcr; Kind = 'Dcr'; Body = @{ properties = @{
                destinations = @{ logAnalytics = @(@{ name = 'new-workspace'; workspaceResourceId = $workspace }) }
            } } }
            $settings += @{ Id = "$group/providers/Microsoft.Compute/virtualMachines/vm/providers/Microsoft.Insights/dataCollectionRuleAssociations/dcr-test"
                Kind = 'Association'; Body = @{ properties = @{ dataCollectionRuleId = $dcr } } }
        } elseif ($sub -eq $second) {
            $settings += @{ Id = "$workspace/providers/Microsoft.Insights/diagnosticSettings/new"
                Kind = 'Diagnostic'; Body = @{ properties = @{ workspaceId = $workspace } } }
        }
        $record = @{ Target = @{ SubscriptionId = $sub; WorkspaceId = $workspace }; Context = $migrationContext
            Destinations = $destinations; NewSettings = $settings; OldSettings = @() }
        $record | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $recordDirectory "$sub.json")
        foreach ($item in $destinations + $settings) {
            [pscustomobject]@{ SubscriptionId = $sub; ResourceId = $item.Id; Result = 'OK' }
        }
    }
    $verifyPath = Join-Path $scratch 'verify_results.csv'
    $resultPath = Join-Path $scratch 'delivery_results.csv'
    $verified | Export-Csv $verifyPath
    $anchor = [DateTime]::UtcNow.Date.AddDays(-1).AddSeconds(12)
    [IO.File]::SetLastWriteTimeUtc($verifyPath, $anchor)

    # ストレージとVMの送信先、Log指定、送信なしをまとめて確認する。
    $mode = 'normal'
    & $scriptPath
    $rows = @(Import-Csv $resultPath)
    Assert-DeliveryTest ($rows.Count -eq 5 -and $requests.Count -eq 4) '同じ保存先は1回、地域が違う保存先は個別に照会'
    Assert-DeliveryTest (@($rows | Where-Object Result -eq 'OK').Count -eq 3) 'ストレージTotalとワークスペースCountが正なら受信あり'
    Assert-DeliveryTest (@($rows | Where-Object { $_.SubscriptionId -eq $first -and $_.Result -eq 'PENDING' }).Count -eq 1) 'Countが0のDCR送信先'
    Assert-DeliveryTest (@($rows | Where-Object { $_.SubscriptionId -eq $third -and $_.Result -eq 'SKIP' }).Count -eq 1) '送信なし'
    $observedStart = [DateTimeOffset]::Parse($requests[0]['timespan'].Split('/')[0]).UtcDateTime
    Assert-DeliveryTest ($observedStart -eq $anchor.AddSeconds(48)) 'step2の更新時刻を次の分まで切り上げる'

    $mode = 'empty'
    $requests.Clear()
    & $scriptPath -Since ([DateTimeOffset]$anchor).AddHours(-1)
    $rows = @(Import-Csv $resultPath)
    Assert-DeliveryTest (@($rows | Where-Object Result -eq 'PENDING').Count -eq 4) 'データなしは未確認'
    $observedStart = [DateTimeOffset]::Parse($requests[0]['timespan'].Split('/')[0]).UtcDateTime
    Assert-DeliveryTest ($observedStart -eq $anchor.AddSeconds(48).AddHours(-1)) '任意の開始時刻'

    $mode = 'error'
    $failed = $false
    try { & $scriptPath } catch { $failed = $true }
    $rows = @(Import-Csv $resultPath)
    Assert-DeliveryTest ($failed -and @($rows | Where-Object Result -eq 'ERROR').Count -eq 1) '取得失敗はCSVに残す'
    Assert-DeliveryTest (@($rows | Where-Object { $_.SubscriptionId -eq $second -and $_.Result -eq 'OK' }).Count -eq 1) '取得失敗後も他Subを確認'

    $requests.Clear()
    & $scriptPath -Since ([DateTimeOffset]::UtcNow)
    $rows = @(Import-Csv $resultPath)
    Assert-DeliveryTest ($requests.Count -eq 0 -and @($rows | Where-Object Result -eq 'PENDING').Count -eq 4) '1分未満ならAPIを呼ばない'
    $failed = $false
    try { & $scriptPath -Since ([DateTimeOffset]::UtcNow.AddHours(1)) } catch { $failed = $true }
    Assert-DeliveryTest ($failed -and $requests.Count -eq 0) '未来の開始時刻'

    # 古い作業記録と別のstep2結果を組み合わせても、対象外やOKにはしない。
    $originalId = $verified[-1].ResourceId
    $verified[-1].ResourceId += '-other'
    $verified | Export-Csv $verifyPath
    $failed = $false
    try { & $scriptPath } catch { $failed = $true }
    $rows = @(Import-Csv $resultPath)
    Assert-DeliveryTest ($failed -and @($rows | Where-Object { $_.SubscriptionId -eq $third -and $_.Result -eq 'ERROR' }).Count -eq 1) '記録とstep2が不一致'
    $verified[-1].ResourceId = $originalId

    # step2が未完了の場合は、受信の照会を始めない。
    $verified[-1].Result = 'NG'
    $verified | Export-Csv $verifyPath
    $requests.Clear()
    $failed = $false
    try { & $scriptPath } catch { $failed = $true }
    Assert-DeliveryTest ($failed -and $requests.Count -eq 0) 'step2がNG'
    $rows = @(Import-Csv $resultPath)
    Assert-DeliveryTest ($rows.Count -eq 1 -and $rows[0].Result -eq 'ERROR') '前回のOKを今回の結果に残さない'
    '受信確認のテストに合格しました。'
}
finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force
}
