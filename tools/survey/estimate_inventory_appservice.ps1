#Requires -Version 7.0
# 管理グループ配下を調べ、実行時間の見積りに使う件数を、全体と、App ServiceのWebアプリがあるサブスクリプション・ないサブスクリプションに分けて集計する。
param(
    [Parameter(Mandatory)][ValidateSet('dev', 'stg', 'prod')][string]$Environment,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated')
)

# ---
# 準備：環境ごとの管理グループ・移行元ワークスペース・旧DCRを指定する。
# 管理グループと旧DCRはmigration/common.ps1と同じ値。prod・stgの移行元ワークスペースは、devと同じ命名で推定した値。
# ---
$environmentSettings = @{
    dev = @{
        ManagementGroup = 'sandbox'
        WorkspaceId = '/subscriptions/43fc6c39-e53d-449d-9871-6d66f95ed2f3/resourceGroups/rg-hub-sand-resource-01/providers/Microsoft.OperationalInsights/workspaces/log-hub-sand-collection-01'
        DcrIds = @(
            '/subscriptions/43fc6c39-e53d-449d-9871-6d66f95ed2f3/resourceGroups/rg-hub-sand-resource-01/providers/Microsoft.Insights/dataCollectionRules/dcr-hub-sand-vmInsights-01'
            '/subscriptions/43fc6c39-e53d-449d-9871-6d66f95ed2f3/resourceGroups/rg-hub-sand-resource-01/providers/Microsoft.Insights/dataCollectionRules/logrule-hub-sand-vm-01'
        )
    }
    stg = @{
        ManagementGroup = 'staging'
        WorkspaceId = '/subscriptions/40c16c7d-02f5-4529-ba94-8b754ccdb03e/resourceGroups/rg-hub-stg-resource-01/providers/Microsoft.OperationalInsights/workspaces/log-hub-stg-collection-01'
        DcrIds = @(
            '/subscriptions/40c16c7d-02f5-4529-ba94-8b754ccdb03e/resourceGroups/rg-hub-stg-resource-01/providers/Microsoft.Insights/dataCollectionRules/dcr-hub-stg-vmInsights-01'
            '/subscriptions/40c16c7d-02f5-4529-ba94-8b754ccdb03e/resourceGroups/rg-hub-stg-resource-01/providers/Microsoft.Insights/dataCollectionRules/logrule-hub-stg-vm-01'
        )
    }
    prod = @{
        ManagementGroup = 'producrion'
        WorkspaceId = '/subscriptions/7f043232-66a7-4d79-a660-fcb22d1644d0/resourceGroups/rg-hub-prod-resource-01/providers/Microsoft.OperationalInsights/workspaces/log-hub-prod-collection-01'
        DcrIds = @(
            '/subscriptions/7f043232-66a7-4d79-a660-fcb22d1644d0/resourceGroups/rg-hub-prod-resource-01/providers/Microsoft.Insights/dataCollectionRules/dcr-hub-prod-vmInsights-01'
            '/subscriptions/7f043232-66a7-4d79-a660-fcb22d1644d0/resourceGroups/rg-hub-prod-resource-01/providers/Microsoft.Insights/dataCollectionRules/logrule-hub-prod-vm-01'
        )
    }
}

$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$armBase = 'https://management.azure.com'
$diagnosticPath = '/providers/Microsoft.Insights/diagnosticSettings'
$associationPath = '/providers/Microsoft.Insights/dataCollectionRuleAssociations'

function Get-AzureJson {
    <#
    .SYNOPSIS
    Azure管理APIへGETだけを送り、応答のJSONを返す。
    .DESCRIPTION
    Azure CLIのログインからアクセストークンを取得し、期限の5分前には取り直す（migration/common.ps1と同じ間隔）。
    一時的なHTTPエラーと通信エラーは、待ってから最大4回まで試す。
    GET以外は送らないため、Azureのリソースや設定は変更しない。
    .PARAMETER Url
    GETするAzure管理APIのURL。APIの版を含める。
    .OUTPUTS
    System.Collections.Hashtable
    応答のJSONを項目名と値の組にした辞書。取得できなければエラーにする。
    #>
    param([string]$Url)
    for ($attempt = 1; ; $attempt++) {
        if (-not $script:token -or [long]$script:token.expires_on -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 300) {
            $script:token = az account get-access-token --output json --only-show-errors | ConvertFrom-Json -AsHashtable
            if ($LASTEXITCODE -ne 0 -or -not $script:token.accessToken) {
                throw 'Azureの認証情報を取得できません。az loginを確認してください。'
            }
        }
        $status = 0
        try {
            $response = Invoke-WebRequest -Uri $Url -Method Get -Headers @{ Authorization = "Bearer $($script:token.accessToken)" } -SkipHttpErrorCheck -TimeoutSec 300
            $status = [int]$response.StatusCode
        }
        catch [System.Net.Http.HttpRequestException], [System.IO.IOException], [System.TimeoutException], [System.Threading.Tasks.TaskCanceledException] {
            if ($attempt -ge 4) {
                throw
            }
        }
        if ($status -and $status -lt 400) {
            return $response.Content | ConvertFrom-Json -AsHashtable
        }
        if ($status -and ($attempt -ge 4 -or $status -notin @(401, 408, 429, 500, 502, 503, 504))) {
            throw "GET失敗 ($status): $Url / $($response.Content)"
        }
        if ($status -eq 401) {
            $script:token = $null
        }
        $delay = 2 * $attempt
        if ($status -and [string]$response.Headers['Retry-After'] -match '^\d+$') {
            $delay = [Math]::Max($delay, [int][string]$response.Headers['Retry-After'])
        }
        Start-Sleep -Seconds $delay
    }
}

function Get-AzureList {
    <#
    .SYNOPSIS
    Azureの一覧を、続きのページも含めて取得する。
    .PARAMETER Url
    一覧を取得するAzure管理APIのURL。
    .OUTPUTS
    一覧の項目。0件の場合は何も返さない。
    #>
    param([string]$Url)
    while ($Url) {
        $page = Get-AzureJson $Url
        $page.value
        $Url = $page.nextLink
    }
}

# ---
# 1. 指定した環境の移行元ワークスペースと旧DCRがあるか確認する。
# 1つでも見つからなければ、調査を始めずに止める。
# ---
$settings = $environmentSettings[$Environment]
$missing = @(foreach ($id in @($settings.WorkspaceId) + $settings.DcrIds) {
    $version = if ($id -like '*/workspaces/*') { '2023-09-01' } else { '2024-03-11' }
    try {
        $null = Get-AzureJson "$armBase${id}?api-version=$version"
    }
    catch {
        "$id / $($_.Exception.Message)"
    }
})
if ($missing.Count) {
    throw "先頭の設定にある$($Environment)のワークスペース・旧DCRを取得できません。IDを確認してください。`n$($missing -join "`n")"
}
$started = [Diagnostics.Stopwatch]::StartNew()
$enabledIds = @(Get-AzureList "$armBase/subscriptions?api-version=2022-12-01" | Where-Object state -eq 'Enabled' | ForEach-Object { $_.subscriptionId })
$getJsonDefinition = ${function:Get-AzureJson}.ToString()
$null = New-Item $OutputDirectory -ItemType Directory -Force

# ---
# 2. 管理グループ配下（子の管理グループを含む）の有効なサブスクリプションと、旧DCRの関連付けを集める。
# ---
$allSubscriptions = @(Get-AzureList "$armBase/providers/Microsoft.Management/managementGroups/$($settings.ManagementGroup)/descendants?api-version=2020-05-01" |
    Where-Object { $_.id -match '^/subscriptions/[^/]+$' } | Sort-Object { $_.name } -Unique)
$subscriptions = @($allSubscriptions | Where-Object { $_.name -in $enabledIds })
$associationIds = @(foreach ($dcrId in $settings.DcrIds) {
    Get-AzureList "$armBase$dcrId/associations?api-version=2022-06-01" | ForEach-Object { $_.id }
})
$reportPath = Join-Path $OutputDirectory "estimate-appservice-$Environment.csv"
if (Test-Path $reportPath) {
    Remove-Item $reportPath
}
$rows = @()
$index = 0
foreach ($subscription in $subscriptions) {
    $index++
    $subscriptionId = $subscription.name
    $timer = [Diagnostics.Stopwatch]::StartNew()
    # ---
    # 3. 移行と同じく、全リソースとストレージの子サービス・Redis Enterpriseの子データベースの診断設定を調べる。
    # 移行元ワークスペースへ送る設定を数え、そのリソースの地域から作成するストレージの数を求める。
    # ---
    $locations = @{}
    $resourceCount = 0
    $webApps = 0
    $listError = ''
    # 一覧を取得できないSubは調べられなかった件数に1件入れ、次のSubへ進む。
    try {
        foreach ($resource in @(Get-AzureList "$armBase/subscriptions/$subscriptionId/resources?api-version=2021-04-01")) {
            $resourceCount++
            $locations[$resource.id] = $resource.location
            # App ServiceのWebアプリを数え、Webアプリのあるサブスクリプションを分けて集計する。
            # 関数アプリとLogic Apps（Standard）は、種類（kind）にfunctionappを含むため数えない。
            if ($resource.type -eq 'Microsoft.Web/sites' -and [string]$resource.kind -notmatch 'functionapp') {
                $webApps++
            }
            if ($resource.type -eq 'Microsoft.Storage/storageAccounts') {
                $services = switch ($resource.kind) {
                    'BlobStorage' { 'blobServices' }
                    'BlockBlobStorage' { 'blobServices' }
                    'FileStorage' { 'fileServices' }
                    default { @('blobServices', 'fileServices', 'queueServices', 'tableServices') }
                }
                foreach ($service in $services) {
                    $locations["$($resource.id)/$service/default"] = $resource.location
                }
            }
            if ($resource.type -eq 'Microsoft.Cache/redisEnterprise') {
                foreach ($database in @(Get-AzureList "$armBase$($resource.id)/databases?api-version=2025-04-01")) {
                    $locations[$database.id] = $resource.location
                }
            }
        }
    }
    catch {
        $listError = "$subscriptionId / $($_.Exception.Message)"
    }
    $workspaceId = $settings.WorkspaceId
    $scans = @($locations.Keys | ForEach-Object -Parallel {
        ${function:Get-AzureJson} = $using:getJsonDefinition
        $script:token = $using:token
        $result = @{ Id = $_; Old = 0; Error = '' }
        try {
            $response = Get-AzureJson "https://management.azure.com$($_)$($using:diagnosticPath)?api-version=2021-05-01-preview"
            $result.Old = @($response.value | Where-Object { $_.properties.workspaceId -eq $using:workspaceId }).Count
        }
        catch {
            # 診断設定に対応しない種類は数えない。それ以外は調べられなかった件数に入れる。
            if ($_.Exception.Message -notmatch 'ResourceTypeNotSupported') {
                $result.Error = $_.Exception.Message
            }
        }
        [pscustomobject]$result
    } -ThrottleLimit 5)
    $oldResources = @($scans | Where-Object Old)
    $regions = @('japaneast') + @(foreach ($scan in $oldResources) {
        $region = ([string]$locations[$scan.Id] -replace '\s', '').ToLowerInvariant()
        if ($region -and $region -ne 'global') {
            $region
        }
    })
    $subscriptionAssociations = @($associationIds | Where-Object { $_ -like "/subscriptions/$subscriptionId/*" })
    $timer.Stop()
    $row = [pscustomobject][ordered]@{
        SubscriptionId = $subscriptionId
        SubscriptionName = $subscription.properties.displayName
        Resources = $resourceCount
        WebApps = $webApps
        ScanTargets = $locations.Count
        OldDiagnosticResources = $oldResources.Count
        OldDiagnosticSettings = [int]($scans | Measure-Object Old -Sum).Sum
        OldAssociations = $subscriptionAssociations.Count
        AssociatedMachines = @($subscriptionAssociations | ForEach-Object { $_ -replace "$associationPath/[^/]+$", '' } | Sort-Object -Unique).Count
        Storages = @($regions | Sort-Object -Unique).Count
        Errors = @($scans | Where-Object Error).Count + [int][bool]$listError
        Seconds = [Math]::Round($timer.Elapsed.TotalSeconds)
        FirstError = @($listError) + @($scans | Where-Object Error | ForEach-Object { "$($_.Id) / $($_.Error)" }) -ne '' | Select-Object -First 1
    }
    $rows += $row
    $row | Export-Csv $reportPath -Encoding utf8BOM -Append
    Write-Host "[$Environment $index/$($subscriptions.Count)] $subscriptionId 調べる件数$($row.ScanTargets) 旧診断$($row.OldDiagnosticResources) 旧関連$($row.OldAssociations) Webアプリ$($row.WebApps) 失敗$($row.Errors) ($($row.Seconds)秒)"
}

# ---
# 4. 見積りに使う合計を、全体・Webアプリのないサブスクリプション・Webアプリのあるサブスクリプションに分けて表示する。
# サブスクリプションごとの内訳はCSVに残す。
# ---
function Get-Summary {
    <#
    .SYNOPSIS
    サブスクリプションごとの行から、見積りに使う合計を求める。
    .PARAMETER Rows
    集計するサブスクリプションの行。0件でもよい。
    .OUTPUTS
    System.Collections.Specialized.OrderedDictionary
    表示する項目名と合計の組。
    #>
    param([object[]]$Rows)
    [ordered]@{
        'サブスクリプション数' = $Rows.Count
        'App ServiceのWebアプリ数' = ($Rows | Measure-Object WebApps -Sum).Sum
        'リソース数' = ($Rows | Measure-Object Resources -Sum).Sum
        '診断設定を調べる件数' = ($Rows | Measure-Object ScanTargets -Sum).Sum
        '旧診断設定のあるリソース数' = ($Rows | Measure-Object OldDiagnosticResources -Sum).Sum
        '旧診断設定の数' = ($Rows | Measure-Object OldDiagnosticSettings -Sum).Sum
        '旧関連付けのあるVM・VMSS数' = ($Rows | Measure-Object AssociatedMachines -Sum).Sum
        '旧関連付けの数' = ($Rows | Measure-Object OldAssociations -Sum).Sum
        '作成するストレージ数' = ($Rows | Measure-Object Storages -Sum).Sum
        '最大のSubの調べる件数' = ($Rows | Measure-Object ScanTargets -Maximum).Maximum
        '調べられなかった件数' = ($Rows | Measure-Object Errors -Sum).Sum
    }
}
$summaries = @(foreach ($group in @($rows), @($rows | Where-Object WebApps -eq 0), @($rows | Where-Object WebApps -gt 0)) {
    Get-Summary $group
})
Write-Host ''
Write-Host "==== $Environment（管理グループ $($settings.ManagementGroup)）===="
Write-Host '項目: 全体 / App Serviceなし / App Serviceあり'
foreach ($label in $summaries[0].Keys) {
    Write-Host "${label}: $(@($summaries | ForEach-Object { [long]$_[$label] }) -join ' / ')"
}
Write-Host "この環境の調査秒数: $([Math]::Round($started.Elapsed.TotalSeconds))"
if ($rows.Count) {
    Write-Host "サブスクリプションごとの内訳: $reportPath"
}
if ($allSubscriptions.Count -gt $rows.Count) {
    Write-Warning "管理グループ配下の$($allSubscriptions.Count - $rows.Count)件のサブスクリプションは、無効か閲覧権限がないため調べていません。"
}
if (-not $allSubscriptions.Count) {
    Write-Warning '管理グループ配下にサブスクリプションがありません。管理グループIDと閲覧権限を確認してください。'
}
if ($summaries[0]['調べられなかった件数']) {
    Write-Warning '調べられなかったリソースがあります。CSVのFirstError列を確認してください。'
}
