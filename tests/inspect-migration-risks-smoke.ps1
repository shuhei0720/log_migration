#Requires -Version 7.0
param([string]$Repository = (Split-Path $PSScriptRoot -Parent))

$ErrorActionPreference = 'Stop'
$checks = 0
$scenarioCount = 6
$scenario = '該当あり'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('inspect-risks-' + [guid]::NewGuid().ToString('N'))
$null = New-Item $scratch -ItemType Directory
$subA = '11111111-1111-1111-1111-111111111111'
$subB = '22222222-2222-2222-2222-222222222222'
$subC = '33333333-3333-3333-3333-333333333333'
$subD = '44444444-4444-4444-4444-444444444444'
$subE = '55555555-5555-5555-5555-555555555555'
$subZ = '99999999-0000-0000-0000-000000000000'
$laws = @{}
foreach ($name in @('dev', 'stg', 'prod')) {
    $laws[$name] = "/subscriptions/99999999-9999-9999-9999-999999999999/resourcegroups/rg-hub/providers/microsoft.operationalinsights/workspaces/log-$name"
}

function Assert-RiskTest {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "$script:scenario / $Message"
    }
}

# 試験用の作業フォルダを作る。common.ps1から環境ごとのcommon_<環境名>.ps1を作り、paramの直後に、
# Azure CLIとAzureへの通信を置き換える関数を加える。
# 並列処理の各実行空間でも同じ応答を返すよう、応答はファイルから読み、要求は1件ずつファイルに残す。
$root = Join-Path $scratch 'repo'
$null = New-Item (Join-Path $root 'migration'), (Join-Path $root 'tools/survey'), (Join-Path $scratch 'empty'), (Join-Path $scratch 'single') -ItemType Directory
Copy-Item (Join-Path $Repository 'tools/survey/inspect_migration_risks.ps1') (Join-Path $root 'tools/survey')
$mocks = @'
# 試験用：Azure CLIとAzureへの通信を、ファイルに置いた応答へ置き換える。
function az {
    $global:LASTEXITCODE = 0
    $arguments = @($args)
    if (($arguments[0..1] -join ' ') -eq 'account get-access-token') {
        return '{"accessToken":"offline.e30.test","expires_on":"4102444800"}'
    }
    throw "想定外のaz: $arguments"
}
function Invoke-RestMethod {
    throw '想定外のInvoke-RestMethod'
}
function Invoke-WebRequest {
    param($Uri, $Method = 'Get', $Headers, $ContentType, $TimeoutSec, $Body, [switch]$SkipHttpErrorCheck, $OperationTimeoutSeconds)
    Set-Content (Join-Path $env:RISK_REQUESTS ([guid]::NewGuid().ToString('N'))) "$Method $Uri"
    $fixture = Get-Content $env:RISK_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $path = [Uri]::UnescapeDataString(([uri]$Uri).AbsolutePath)
    $response = @{ StatusCode = 200; Headers = @{}; Content = '{"value":[]}' }
    $denied = '{"error":{"code":"AuthorizationFailed"}}'
    if ($path -match '^/providers/Microsoft\.Management/managementGroups/([^/]+)/descendants$') {
        $pages = $fixture.Groups[$Matches[1]]
        if ($pages -eq 'Fail') {
            $response.StatusCode = 403
            $response.Content = $denied
        }
        elseif ($Uri -match 'page=2') {
            $response.Content = ConvertTo-Json @{ value = @($pages[1]) } -Depth 10 -Compress
        }
        else {
            $response.Content = ConvertTo-Json @{ value = @($pages[0]); nextLink = "https://management.azure.com$path`?api-version=2020-05-01&page=2" } -Depth 10 -Compress
        }
    }
    elseif ($path -eq '/subscriptions') {
        $response.Content = ConvertTo-Json @{ value = @($fixture.Subscriptions) } -Depth 10 -Compress
    }
    elseif ($path -match '^/subscriptions/([^/]+)/resources$') {
        $pages = $fixture.Resources[$Matches[1]]
        if ($Matches[1] -in $fixture.FailList) {
            $response.StatusCode = 403
            $response.Content = $denied
        }
        elseif ($Uri -match 'page=2') {
            $response.Content = ConvertTo-Json @{ value = @($pages[1]) } -Depth 10 -Compress
        }
        else {
            $response.Content = ConvertTo-Json @{ value = @($pages[0]); nextLink = "https://management.azure.com/subscriptions/$($Matches[1])/resources?api-version=2021-04-01&page=2" } -Depth 10 -Compress
        }
    }
    elseif ($path -match '/providers/Microsoft\.Security$') {
        $response.Content = ConvertTo-Json @{ resourceTypes = @($fixture.SecurityTypes) } -Depth 10 -Compress
    }
    elseif ($path -match '/databases$') {
        $response.Content = ConvertTo-Json @{ value = @($fixture.Databases[$path -replace '/databases$', ''] | ForEach-Object { @{ id = $_ } }) } -Depth 10 -Compress
    }
    elseif ($path -match '^(.+)/providers/Microsoft\.Insights/diagnosticSettings$') {
        $settings = $fixture.Settings[$Matches[1]]
        if ($settings -eq 'NotSupported') {
            $response.StatusCode = 400
            $response.Content = '{"error":{"code":"ResourceTypeNotSupported"}}'
        }
        elseif ($settings -eq 'Fail') {
            $response.StatusCode = 403
            $response.Content = $denied
        }
        else {
            $response.Content = ConvertTo-Json @{ value = @($settings) } -Depth 10 -Compress
        }
    }
    else {
        throw "想定外のURL: $Uri"
    }
    [pscustomobject]$response
}
'@
$source = Get-Content (Join-Path $Repository 'migration/common.ps1') -Raw
$parameterLine = 'param([switch]$SkipCsv)'
Assert-RiskTest $source.Contains($parameterLine) 'common.ps1のparamの行が見つからない'
Assert-RiskTest $source.Contains("`$environment = 'dev'") 'common.ps1の$environmentの行が見つからない'
$groups = @{}
foreach ($name in $laws.Keys) {
    $common = ($source -replace "(?m)^\`$targetWorkspaceId = '[^']*'", "`$targetWorkspaceId = '$($laws[$name])'").Replace("`$environment = 'dev'", "`$environment = '$name'")
    $common = $common.Replace($parameterLine, "$parameterLine`n$mocks")
    [IO.File]::WriteAllText((Join-Path $root "migration/common_$name.ps1"), $common, [Text.UTF8Encoding]::new($true))
    # この環境の管理グループ名を、common.ps1の設定から読む。
    $groups[$name] = [regex]::Match($source, "(?s)\n    $name = @\{.*?ManagementGroup = '([^']+)'").Groups[1].Value
    Assert-RiskTest ([bool]$groups[$name]) "common.ps1から${name}の管理グループを読めない"
}
Copy-Item (Join-Path $root 'migration/common_stg.ps1') (Join-Path $scratch 'single')
$tool = Join-Path $root 'tools/survey/inspect_migration_risks.ps1'
$output = Join-Path $scratch 'generated'
$env:RISK_FIXTURE = Join-Path $scratch 'fixture.json'
$env:RISK_REQUESTS = Join-Path $scratch 'requests'

# 応答を作る。oldは開発環境の移行元宛ての旧設定。st1はFileStorage、st2はBlockBlobStorage、st3はStorageV2。
$group = "/subscriptions/$subA/resourceGroups/rg-app"
$id = @{}
foreach ($name in @('plain', 'kept', 'keptOff', 'multi', 'far', 'other', 'unread')) {
    $id[$name] = "$group/providers/Microsoft.Network/networkSecurityGroups/$name"
}
foreach ($name in @('st1', 'st2', 'st3')) {
    $id[$name] = "$group/providers/Microsoft.Storage/storageAccounts/$name"
}
$id.world = "$group/providers/Microsoft.Network/trafficManagerProfiles/world"
$id.redis = "$group/providers/Microsoft.Cache/redisEnterprise/redis"
$id.db = "$($id.redis)/databases/default"
$id.onlyB = "/subscriptions/$subB/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/only"
$id.c1 = "/subscriptions/$subC/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/c1"
$id.c2 = "/subscriptions/$subC/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/c2"
$id.onlyE = "/subscriptions/$subE/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/only"
$old = @{ name = 'old'; properties = @{ workspaceId = $laws.dev; logs = @(@{ categoryGroup = 'allLogs'; enabled = $true; retentionPolicy = @{ enabled = $false; days = 0 } }) } }
$elsewhere = '/subscriptions/x/resourceGroups/x/providers/Microsoft.OperationalInsights/workspaces/other'
$nsgType = 'Microsoft.Network/networkSecurityGroups'
$fixture = @{
    FailList = @()
    # 開発環境の管理グループには、子管理グループ、該当のあるA、該当のないB、無効なDがある。
    Groups = @{
        $groups.dev = @(
            @(
                @{ id = '/providers/Microsoft.Management/managementGroups/child'; type = 'Microsoft.Management/managementGroups'; properties = @{ displayName = 'child' } }
                @{ id = "/subscriptions/$subB"; type = '/subscriptions'; properties = @{ displayName = 'sub-b' } }
            ),
            @(
                @{ id = "/subscriptions/$subA"; type = '/subscriptions'; properties = @{ displayName = '検証サブ A' } }
                @{ id = "/subscriptions/$subD"; type = '/subscriptions'; properties = @{ displayName = 'sub-d' } }
            )
        )
        $groups.stg = @(@(@{ id = "/subscriptions/$subC"; type = '/subscriptions'; properties = @{ displayName = 'sub-c' } }), @())
        $groups.prod = @(@(@{ id = "/subscriptions/$subE"; type = '/subscriptions'; properties = @{ displayName = 'sub-e' } }), @())
    }
    Subscriptions = @(
        @{ subscriptionId = $subA; state = 'Enabled' }
        @{ subscriptionId = $subB; state = 'Enabled' }
        @{ subscriptionId = $subC; state = 'Enabled' }
        @{ subscriptionId = $subD; state = 'Disabled' }
        @{ subscriptionId = $subE; state = 'Enabled' }
        @{ subscriptionId = $subZ; state = 'Enabled' }
    )
    SecurityTypes = @(
        @{ resourceType = 'pricings'; locations = @('Austria East') }
        @{ resourceType = 'defenderForStorageSettings'; locations = @('Japan East', 'Japan West') }
    )
    Resources = @{
        $subA = @(
            @(
                @{ id = $id.plain; type = $nsgType; location = 'japaneast' }
                @{ id = $id.kept; type = $nsgType; location = 'japaneast' }
                @{ id = $id.keptOff; type = $nsgType; location = 'japaneast' }
                @{ id = $id.multi; type = $nsgType; location = 'japaneast' }
                @{ id = $id.st1; type = 'Microsoft.Storage/storageAccounts'; kind = 'FileStorage'; location = 'japaneast' }
            ),
            @(
                @{ id = $id.far; type = $nsgType; location = 'austriaeast' }
                @{ id = $id.other; type = $nsgType; location = 'austriaeast' }
                @{ id = $id.unread; type = $nsgType; location = 'japaneast' }
                @{ id = $id.world; type = 'Microsoft.Network/trafficManagerProfiles'; location = 'global' }
                @{ id = $id.st2; type = 'Microsoft.Storage/storageAccounts'; kind = 'BlockBlobStorage'; location = 'japaneast' }
                @{ id = $id.st3; type = 'Microsoft.Storage/storageAccounts'; kind = 'StorageV2'; location = 'japaneast' }
                @{ id = $id.redis; type = 'Microsoft.Cache/redisEnterprise'; location = 'japaneast' }
            )
        )
        $subB = @(@(@{ id = $id.onlyB; type = $nsgType; location = 'japaneast' }), @())
        $subC = @(@(@{ id = $id.c1; type = $nsgType; location = 'japaneast' }), @(@{ id = $id.c2; type = $nsgType; location = 'austriaeast' }))
        $subE = @(@(@{ id = $id.onlyE; type = $nsgType; location = 'japaneast' }), @())
    }
    Databases = @{ $id.redis = @($id.db) }
    Settings = @{
        $id.plain = @($old)
        # 保持期間が有効なログとメトリックがある旧設定。
        $id.kept = @(@{ name = 'old-kept'; properties = @{
            workspaceId = $laws.dev
            logs = @(@{ category = 'a'; enabled = $true; retentionPolicy = @{ enabled = $true; days = 30 } }, @{ category = 'b'; enabled = $true; retentionPolicy = @{ enabled = $false; days = 0 } })
            metrics = @(@{ category = 'AllMetrics'; enabled = $true; retentionPolicy = @{ enabled = $true; days = 90 } })
        } })
        # 保持期間が無効、または0日の旧設定は、新規作成できる。
        $id.keptOff = @(@{ name = 'old-off'; properties = @{
            workspaceId = $laws.dev
            logs = @(@{ category = 'a'; enabled = $true; retentionPolicy = @{ enabled = $false; days = 30 } }, @{ category = 'b'; enabled = $true; retentionPolicy = @{ enabled = $true; days = 0 } })
        } })
        $id.multi = @(@{ name = 'old 複数'; properties = @{ workspaceId = $laws.dev; storageAccountId = '/sa'; eventHubAuthorizationRuleId = '/eh'; eventHubName = 'hub' } })
        $id.far = @($old)
        # 移行元宛てではない診断設定は、保持期間やほかの送信先があっても対象外。
        $id.other = @(@{ name = 'custom'; properties = @{ workspaceId = $elsewhere; storageAccountId = '/sa'; logs = @(@{ category = 'a'; enabled = $true; retentionPolicy = @{ enabled = $true; days = 30 } }) } })
        $id.unread = 'Fail'
        $id.world = @($old)
        "$($id.st1)/fileServices/default" = @($old)
        "$($id.st1)/blobServices/default" = @($old)
        "$($id.st1)/queueServices/default" = 'NotSupported'
        "$($id.st2)/blobServices/default" = @($old)
        "$($id.st2)/fileServices/default" = @(@{ name = 'old-file'; properties = @{ workspaceId = $laws.dev; storageAccountId = '/sa' } })
        "$($id.st2)/tableServices/default" = 'Fail'
        "$($id.st3)/blobServices/default" = @($old)
        "$($id.st3)/fileServices/default" = @($old)
        "$($id.st3)/queueServices/default" = @($old)
        "$($id.st3)/tableServices/default" = @($old)
        $id.db = @(@{ name = 'old-db'; properties = @{ workspaceId = $laws.dev.ToUpperInvariant(); marketplacePartnerId = '/partner' } })
        # 検証環境では、検証環境の移行元宛てだけが旧設定。開発環境の移行元宛ては対象外。
        $id.c1 = @(
            @{ name = 'old-stg'; properties = @{ workspaceId = $laws.stg; serviceBusRuleId = '/sb' } }
            @{ name = 'to-dev'; properties = @{ workspaceId = $laws.dev; storageAccountId = '/sa' } }
        )
        $id.c2 = @(@{ name = 'old-stg'; properties = @{ workspaceId = $laws.stg } })
        $id.onlyE = @(@{ name = 'to-dev'; properties = @{ workspaceId = $laws.dev; storageAccountId = '/sa' } })
    }
}

function Invoke-RiskTool {
    # 応答を置き、調査スクリプトを別プロセスで実行して、終了コード・画面出力・環境ごとの結果CSVを返す。
    param($Fixture, [string]$CommonDirectory)
    Set-Content $env:RISK_FIXTURE (ConvertTo-Json $Fixture -Depth 12) -Encoding utf8
    Remove-Item $env:RISK_REQUESTS, $output -Recurse -Force -ErrorAction SilentlyContinue
    $null = New-Item $env:RISK_REQUESTS -ItemType Directory
    $arguments = @('-OutputDirectory', $output)
    if ($CommonDirectory) {
        $arguments += @('-CommonDirectory', $CommonDirectory)
    }
    $text = (pwsh -NoProfile -File $tool @arguments 2>&1 | Out-String)
    $run = @{
        ExitCode = $LASTEXITCODE
        Text = $text
        Files = @(Get-ChildItem $output -File -ErrorAction SilentlyContinue | ForEach-Object Name | Sort-Object)
        Requests = @(Get-ChildItem $env:RISK_REQUESTS -File | ForEach-Object { Get-Content $_.FullName })
    }
    foreach ($name in @('dev', 'stg', 'prod')) {
        $path = Join-Path $output "migration_risks_$name.csv"
        $run[$name] = @(if (Test-Path $path) { Import-Csv $path -Encoding UTF8 })
    }
    $run
}

try {
    # ---
    # 1. 該当あり：3つの環境を順に調べ、取りこぼし・保持期間・ほかの送信先・保存先を作れない地域・読めないリソースを見つける。
    # ---
    $run = Invoke-RiskTool $fixture
    Assert-RiskTest ($run.ExitCode -eq 0) "終了コードが0でない: $($run.Text)"
    Assert-RiskTest (($run.Files -join ',') -eq 'migration_risks_dev.csv,migration_risks_prod.csv,migration_risks_stg.csv') "環境ごとのCSVがない: $($run.Files -join ',')"
    $missed = @($run.dev | Where-Object Check -eq '取りこぼし')
    Assert-RiskTest ($missed.Count -eq 2) "取りこぼしが2件でない: $($missed.Count)"
    Assert-RiskTest ("$($id.st1)/blobServices/default" -in $missed.ResourceId) 'FileStorageのBlobの旧設定を見つけていない'
    Assert-RiskTest ("$($id.st2)/fileServices/default" -in $missed.ResourceId) 'BlockBlobStorageのFileの旧設定を見つけていない'
    Assert-RiskTest (@($run.dev | Where-Object { $_.ResourceId -like "$($id.st3)/*" }).Count -eq 0) 'StorageV2の子サービスを該当にしている'
    $kept = @($run.dev | Where-Object Check -eq '保持期間')
    Assert-RiskTest ($kept.Count -eq 1 -and $kept[0].SettingName -eq 'old-kept') "保持期間が有効な旧設定だけを見つけていない: $($kept.SettingName -join ',')"
    Assert-RiskTest ($kept[0].Detail -like '*30・90日*') "保持期間の日数がない: $($kept[0].Detail)"
    $others = @($run.dev | Where-Object Check -eq 'ほかの送信先')
    Assert-RiskTest ($others.Count -eq 2) "ほかの送信先が2件でない: $($others.Count)"
    Assert-RiskTest (@($others | Where-Object { $_.SettingName -eq 'old 複数' -and $_.Detail -like 'ストレージ・Event Hubへも*' }).Count -eq 1) '複数の送信先の種類がない'
    Assert-RiskTest (@($others | Where-Object { $_.ResourceId -eq $id.db -and $_.Detail -like 'パートナーへも*' }).Count -eq 1) 'Redis Enterpriseの子データベースを調べていない'
    Assert-RiskTest (@($others | Where-Object SettingName -eq 'old-file').Count -eq 0) '取りこぼす旧設定のほかの送信先を数えている'
    $regions = @($run.dev | Where-Object Check -eq '保存先を作れない地域')
    Assert-RiskTest ($regions.Count -eq 1 -and $regions[0].ResourceId -eq $id.far -and $regions[0].Detail -like 'austriaeast*') "扱えない地域のリソースだけを見つけていない: $($regions.ResourceId -join ',')"
    $unread = @($run.dev | Where-Object Check -eq '調査失敗')
    Assert-RiskTest ($unread.Count -eq 2 -and $id.unread -in $unread.ResourceId -and "$($id.st2)/tableServices/default" -in $unread.ResourceId) "読めないリソースを結果に残していない: $($unread.ResourceId -join ',')"
    Assert-RiskTest (@($run.dev | Where-Object { $_.ResourceId -in @($id.plain, $id.keptOff, $id.other, $id.world) }).Count -eq 0) '該当しない設定を結果に入れている'
    Assert-RiskTest (@($run.dev | Where-Object SubscriptionId -ne $subA).Count -eq 0) '該当のないサブスクリプションの行がある'
    Assert-RiskTest (@($run.dev | Where-Object SubscriptionName -ne '検証サブ A').Count -eq 0) '管理グループから読んだ名前をSubscriptionNameに入れていない'
    Assert-RiskTest ($run.Text -match "dev: 管理グループ $($groups.dev) 配下の 2 サブスクリプション") "対象の数が違う: $($run.Text)"
    Assert-RiskTest ($run.Text -match '状態がEnabledでない 1 サブスクリプションは調べません') '無効なサブスクリプションを表示していない'
    Assert-RiskTest ($run.Text -match "検証サブ A \($subA\): .*取りこぼし 2件" -and $run.Text -match "sub-b \($subB\): 該当なし") "画面の件数が違う: $($run.Text)"
    Assert-RiskTest ($run.Text -match 'devの合計: .*取りこぼし 2件' -and $run.Text -match 'prodの合計: 該当なし') "合計が違う: $($run.Text)"
    # 検証環境は、検証環境の移行元宛てだけを旧設定として調べる。
    Assert-RiskTest ($run.stg.Count -eq 2 -and @($run.stg | Where-Object SubscriptionId -ne $subC).Count -eq 0) "検証環境の行が2件でない: $($run.stg.Count)"
    Assert-RiskTest (@($run.stg | Where-Object { $_.Check -eq 'ほかの送信先' -and $_.ResourceId -eq $id.c1 -and $_.SettingName -eq 'old-stg' -and $_.Detail -like 'Service Busへも*' }).Count -eq 1) '検証環境の旧設定のほかの送信先を見つけていない'
    Assert-RiskTest (@($run.stg | Where-Object { $_.Check -eq '保存先を作れない地域' -and $_.ResourceId -eq $id.c2 }).Count -eq 1) '検証環境の扱えない地域を見つけていない'
    Assert-RiskTest ($run.prod.Count -eq 0 -and (Get-Content (Join-Path $output 'migration_risks_prod.csv') -Raw) -match '"SubscriptionId","SubscriptionName","Check","ResourceId","SettingName","Detail"') '該当のない環境が見出しだけのCSVになっていない'
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -notmatch '^Get ' }).Count -eq 0) 'GET以外を送っている'
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -match "$subD|$subZ" }).Count -eq 0) '無効なサブスクリプション、または管理グループ外のサブスクリプションを調べている'
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -match 'descendants.*page=2' }).Count -eq 3) '管理グループ配下の2ページ目を読んでいない'
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -match 'resources.*page=2' }).Count -eq 4) 'リソース一覧の2ページ目を読んでいない'

    # ---
    # 2. 一覧を読めないサブスクリプション：結果に残し、残りのサブスクリプションと環境を調べてからエラーにする。
    # ---
    $scenario = 'サブスクリプションの失敗'
    $broken = $fixture.Clone()
    $broken.FailList = @($subB)
    $run = Invoke-RiskTool $broken
    Assert-RiskTest ($run.ExitCode -ne 0 -and $run.Text -match '調べられなかった環境またはサブスクリプションがあります') "エラーにしていない: $($run.Text)"
    Assert-RiskTest (@($run.dev | Where-Object { $_.SubscriptionId -eq $subB -and $_.Check -eq '調査失敗' -and -not $_.ResourceId }).Count -eq 1) '失敗したサブスクリプションを結果に残していない'
    Assert-RiskTest (@($run.dev | Where-Object { $_.SubscriptionId -eq $subA -and $_.Check -eq '取りこぼし' }).Count -eq 2) '次のサブスクリプションを調べていない'
    Assert-RiskTest ($run.stg.Count -eq 2) '次の環境を調べていない'

    # ---
    # 3. 管理グループを読めない環境：結果に残し、残りの環境を調べてからエラーにする。
    # ---
    $scenario = '環境の失敗'
    $broken = $fixture.Clone()
    $broken.Groups = $fixture.Groups.Clone()
    $broken.Groups[$groups.prod] = 'Fail'
    $run = Invoke-RiskTool $broken
    Assert-RiskTest ($run.ExitCode -ne 0 -and $run.Text -match 'prod: 調べられません') "エラーにしていない: $($run.Text)"
    Assert-RiskTest ($run.prod.Count -eq 1 -and $run.prod[0].Check -eq '調査失敗' -and -not $run.prod[0].SubscriptionId) '失敗した環境を結果に残していない'
    Assert-RiskTest (@($run.dev | Where-Object Check -eq '取りこぼし').Count -eq 2 -and $run.stg.Count -eq 2) '残りの環境を調べていない'
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -match $subE }).Count -eq 0) '失敗した環境のサブスクリプションを調べている'

    # ---
    # 4. Defenderの地域を読めない：該当なしとせず、そのサブスクリプションを調査失敗にする。
    # ---
    $scenario = '地域の一覧なし'
    $noRegions = $fixture.Clone()
    $noRegions.SecurityTypes = @(@{ resourceType = 'pricings'; locations = @('Japan East') })
    $run = Invoke-RiskTool $noRegions
    Assert-RiskTest ($run.ExitCode -ne 0) 'エラーにしていない'
    Assert-RiskTest (@($run.dev | Where-Object { $_.Check -eq '調査失敗' -and $_.Detail -like '*地域を取得できません*' }).Count -eq 1) '地域を読めないことを結果に残していない'
    Assert-RiskTest (@($run.dev | Where-Object Check -eq '取りこぼし').Count -eq 2) '地域以外の該当を結果に残していない'

    # ---
    # 5. フォルダの指定：指定したフォルダのcommon_<環境名>.ps1だけを読む。
    # ---
    $scenario = 'フォルダの指定'
    $run = Invoke-RiskTool $fixture (Join-Path $scratch 'single')
    Assert-RiskTest ($run.ExitCode -eq 0) "終了コードが0でない: $($run.Text)"
    Assert-RiskTest (($run.Files -join ',') -eq 'migration_risks_stg.csv' -and $run.stg.Count -eq 2) "指定したフォルダの環境だけを調べていない: $($run.Files -join ',')"
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -match "$subA|$subE" }).Count -eq 0) 'ほかの環境のサブスクリプションを調べている'

    # ---
    # 6. common_<環境名>.ps1がない：Azureへ何も送らずに止める。
    # ---
    $scenario = 'commonなし'
    $run = Invoke-RiskTool $fixture (Join-Path $scratch 'empty')
    Assert-RiskTest ($run.ExitCode -ne 0 -and $run.Text -match 'common_<環境名>\.ps1がありません') "エラーにしていない: $($run.Text)"
    Assert-RiskTest ($run.Requests.Count -eq 0 -and $run.Files.Count -eq 0) 'Azureへ要求を送っている、またはCSVを書き出している'

    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    Remove-Item $scratch -Recurse -Force
}
