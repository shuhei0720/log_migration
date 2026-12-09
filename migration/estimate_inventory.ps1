#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1') -SkipCsv

# ---
# 1. common.ps1で指定した環境の管理グループ配下から、有効なサブスクリプションを集める。
# 子の管理グループの配下も含める。AzureへはGETだけを送り、リソースや設定は変更しない。
# ---
$subscriptionId = $settings.HubSubscriptionId
$members = @()
$page = "https://management.azure.com/providers/Microsoft.Management/managementGroups/$($settings.ManagementGroup)/descendants?api-version=2020-05-01"
while ($page) {
    $response = Invoke-ArmRequest -ResourceId $page
    $members += @($response.value | Where-Object { $_.id -match '^/subscriptions/[^/]+$' })
    $page = $response.nextLink
}
$enabledIds = @()
$page = 'https://management.azure.com/subscriptions?api-version=2022-12-01'
while ($page) {
    $response = Invoke-ArmRequest -ResourceId $page
    $enabledIds += @($response.value | Where-Object state -eq 'Enabled' | ForEach-Object { $_.subscriptionId })
    $page = $response.nextLink
}
$members = @($members | Where-Object { $_.name -in $enabledIds } | Sort-Object { $_.name } -Unique)
if (-not $members.Count) {
    throw "管理グループ配下に有効なサブスクリプションがありません: $($settings.ManagementGroup)"
}

# ---
# 2. サブスクリプションごとに、移行と同じ処理で旧診断設定・旧DCR関連付けを探し、件数と調査時間を記録する。
# 調査時間は、precheck・step1・step2・step4が毎回行う旧設定の調査にかかる時間の目安になる。
# 1件ごとにCSVへ追記し、途中で止まってもそこまでの結果を残す。
# ---
$reportPath = Join-Path $PSScriptRoot 'inventory_results.csv'
if (Test-Path $reportPath) {
    Remove-Item $reportPath
}
$index = 0
foreach ($member in $members) {
    $index++
    $subscriptionId = $member.name
    $row = [ordered]@{
        SubscriptionId = $subscriptionId
        SubscriptionName = $member.properties.displayName
        Resources = ''
        OldDiagnosticResources = ''
        OldDiagnosticSettings = ''
        OldAssociations = ''
        AssociatedMachines = ''
        Regions = ''
        ScanSeconds = ''
        Result = 'ERROR'
        Detail = ''
    }
    try {
        # 旧診断設定を付けたリソースの地域を調べるため、リソースの一覧を取得する。
        $resourceLocations = @{}
        $page = "https://management.azure.com/subscriptions/$subscriptionId/resources?api-version=2021-04-01"
        while ($page) {
            $response = Invoke-ArmRequest -ResourceId $page
            foreach ($resource in $response.value) {
                $resourceLocations[$resource.id] = $resource.location
            }
            $page = $response.nextLink
        }
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $plan = Get-MigrationPlan -Target @{ SubscriptionId = $subscriptionId } -OnlyOldSettings
        $timer.Stop()
        $diagnosticIds = @($plan.OldSettings | Where-Object Kind -eq 'Diagnostic' | ForEach-Object { $_.Id })
        $diagnosticParents = @($diagnosticIds | ForEach-Object { $_ -replace "$diagnosticPath/[^/]+$", '' } | Sort-Object -Unique)
        $associationIds = @($plan.OldSettings | Where-Object Kind -eq 'Association' | ForEach-Object { $_.Id })
        # ストレージの子サービスは一覧に出ないため、親のアカウントの地域を使う。地域が空欄・globalなら東日本とする。
        $regions = @(foreach ($parent in $diagnosticParents) {
            $id = $parent
            while ($id -and -not $resourceLocations.ContainsKey($id)) {
                $id = $id.Substring(0, $id.LastIndexOf('/'))
            }
            $region = ([string]$resourceLocations[$id] -replace '\s', '').ToLowerInvariant()
            if (-not $region -or $region -eq 'global') {
                $region = 'japaneast'
            }
            $region
        })
        $row.Resources = $resourceLocations.Count
        $row.OldDiagnosticResources = $diagnosticParents.Count
        $row.OldDiagnosticSettings = $diagnosticIds.Count
        $row.OldAssociations = $associationIds.Count
        $row.AssociatedMachines = @($associationIds | ForEach-Object { $_ -replace "$associationPath/[^/]+$", '' } | Sort-Object -Unique).Count
        $row.Regions = (@($regions | Sort-Object -Unique) -join ' ')
        $row.ScanSeconds = [Math]::Round($timer.Elapsed.TotalSeconds, 1)
        $row.Result = 'OK'
    }
    catch {
        $row.Detail = $_.Exception.Message
    }
    [pscustomobject]$row | Export-Csv $reportPath -Encoding utf8BOM -Append
    Write-Host "[$index/$($members.Count)] $subscriptionId $($row.Result) リソース$($row.Resources)件 旧診断$($row.OldDiagnosticResources)件 旧関連$($row.OldAssociations)件 調査$($row.ScanSeconds)秒"
}

# ---
# 3. 調べられなかったサブスクリプションがあれば、最後に知らせる。
# ---
$results = @(Import-Csv $reportPath)
if (@($results | Where-Object Result -ne 'OK').Count) {
    throw "調べられなかったサブスクリプションがあります。$reportPath のDetail列を確認してください。"
}
Write-Host "$($results.Count)件を調べました。結果: $reportPath"
