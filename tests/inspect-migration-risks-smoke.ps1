#Requires -Version 7.0
param([string]$Repository = (Split-Path $PSScriptRoot -Parent))

$ErrorActionPreference = 'Stop'
$checks = 0
$scenarioCount = 5
$scenario = '該当あり'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('inspect-risks-' + [guid]::NewGuid().ToString('N'))
$null = New-Item $scratch -ItemType Directory
$subA = '11111111-1111-1111-1111-111111111111'
$subB = '22222222-2222-2222-2222-222222222222'
$law = '/subscriptions/99999999-9999-9999-9999-999999999999/resourcegroups/rg-hub/providers/microsoft.operationalinsights/workspaces/log-source'

function Assert-RiskTest {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "$script:scenario / $Message"
    }
}

# 試験用の作業フォルダを作る。common.ps1の写しのparamの直後に、Azure CLIとAzureへの通信を置き換える関数を加える。
# CSVの読込みと並列処理の各実行空間でも同じ応答を返すよう、応答はファイルから読み、要求は1件ずつファイルに残す。
$root = Join-Path $scratch 'repo'
$null = New-Item (Join-Path $root 'migration'), (Join-Path $root 'tools/survey') -ItemType Directory
Copy-Item (Join-Path $Repository 'tools/survey/inspect_migration_risks.ps1') (Join-Path $root 'tools/survey')
$mocks = @'
# 試験用：Azure CLIとAzureへの通信を、ファイルに置いた応答へ置き換える。
function az {
    $fixture = Get-Content $env:RISK_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $global:LASTEXITCODE = 0
    $arguments = @($args)
    if (($arguments[0..2] -join ' ') -eq 'account list --all') {
        return (ConvertTo-Json @($fixture.Accounts) -EscapeHandling EscapeNonAscii -Compress)
    }
    if (($arguments[0..1] -join ' ') -eq 'account get-access-token') {
        return '{"accessToken":"offline.e30.test","expires_on":"4102444800"}'
    }
    throw "想定外のaz: $arguments"
}
function Invoke-RestMethod {
    @(@{ name = 'Japan East'; shortName = 'jpe' }, @{ name = 'Austria East'; shortName = 'ate' })
}
function Invoke-WebRequest {
    param($Uri, $Method = 'Get', $Headers, $ContentType, $TimeoutSec, $Body, [switch]$SkipHttpErrorCheck, $OperationTimeoutSeconds)
    Set-Content (Join-Path $env:RISK_REQUESTS ([guid]::NewGuid().ToString('N'))) "$Method $Uri"
    $fixture = Get-Content $env:RISK_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $path = [Uri]::UnescapeDataString(([uri]$Uri).AbsolutePath)
    $response = @{ StatusCode = 200; Headers = @{}; Content = '{"value":[]}' }
    if ($path -match '^/subscriptions/([^/]+)/resources$') {
        $pages = $fixture.Resources[$Matches[1]]
        if ($Matches[1] -in $fixture.FailList) {
            $response.StatusCode = 403
            $response.Content = '{"error":{"code":"AuthorizationFailed"}}'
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
            $response.Content = '{"error":{"code":"AuthorizationFailed"}}'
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
$common = (Get-Content (Join-Path $Repository 'migration/common.ps1') -Raw) -replace "(?m)^\`$targetWorkspaceId = '[^']*'", "`$targetWorkspaceId = '$law'"
$parameterLine = 'param([switch]$SkipCsv)'
Assert-RiskTest $common.Contains($parameterLine) 'common.ps1のparamの行が見つからない'
$common = $common.Replace($parameterLine, "$parameterLine`n$mocks")
[IO.File]::WriteAllText((Join-Path $root 'migration/common.ps1'), $common, [Text.UTF8Encoding]::new($true))
$tool = Join-Path $root 'tools/survey/inspect_migration_risks.ps1'
$csvPath = Join-Path $root 'migration/targets.csv'
$output = Join-Path $scratch 'generated'
$resultPath = Join-Path $output 'migration_risks_dev.csv'
$env:RISK_FIXTURE = Join-Path $scratch 'fixture.json'
$env:RISK_REQUESTS = Join-Path $scratch 'requests'
$header = 'SubscriptionName,ResourceGroup,StorageAccount,WorkspaceName,LogDestination,VmLogDestination'

# 応答を作る。oldは移行元宛ての旧設定。st1はFileStorage、st2はBlockBlobStorage、st3はStorageV2。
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
$old = @{ name = 'old'; properties = @{ workspaceId = $law; logs = @(@{ categoryGroup = 'allLogs'; enabled = $true; retentionPolicy = @{ enabled = $false; days = 0 } }) } }
$elsewhere = '/subscriptions/x/resourceGroups/x/providers/Microsoft.OperationalInsights/workspaces/other'
$fixture = @{
    FailList = @()
    Accounts = @(@{ id = $subA; name = '検証サブ A' }, @{ id = $subB; name = 'sub-b' })
    SecurityTypes = @(
        @{ resourceType = 'pricings'; locations = @('Austria East') }
        @{ resourceType = 'defenderForStorageSettings'; locations = @('Japan East', 'Japan West') }
    )
    Resources = @{
        $subA = @(
            @(
                @{ id = $id.plain; type = 'Microsoft.Network/networkSecurityGroups'; location = 'japaneast' }
                @{ id = $id.kept; type = 'Microsoft.Network/networkSecurityGroups'; location = 'japaneast' }
                @{ id = $id.keptOff; type = 'Microsoft.Network/networkSecurityGroups'; location = 'japaneast' }
                @{ id = $id.multi; type = 'Microsoft.Network/networkSecurityGroups'; location = 'japaneast' }
                @{ id = $id.st1; type = 'Microsoft.Storage/storageAccounts'; kind = 'FileStorage'; location = 'japaneast' }
            ),
            @(
                @{ id = $id.far; type = 'Microsoft.Network/networkSecurityGroups'; location = 'austriaeast' }
                @{ id = $id.other; type = 'Microsoft.Network/networkSecurityGroups'; location = 'austriaeast' }
                @{ id = $id.unread; type = 'Microsoft.Network/networkSecurityGroups'; location = 'japaneast' }
                @{ id = $id.world; type = 'Microsoft.Network/trafficManagerProfiles'; location = 'global' }
                @{ id = $id.st2; type = 'Microsoft.Storage/storageAccounts'; kind = 'BlockBlobStorage'; location = 'japaneast' }
                @{ id = $id.st3; type = 'Microsoft.Storage/storageAccounts'; kind = 'StorageV2'; location = 'japaneast' }
                @{ id = $id.redis; type = 'Microsoft.Cache/redisEnterprise'; location = 'japaneast' }
            )
        )
        $subB = @(@(@{ id = "/subscriptions/$subB/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/only"; type = 'Microsoft.Network/networkSecurityGroups'; location = 'japaneast' }), @())
    }
    Databases = @{ $id.redis = @($id.db) }
    Settings = @{
        $id.plain = @($old)
        # 保持期間が有効なログとメトリックがある旧設定。
        $id.kept = @(@{ name = 'old-kept'; properties = @{
            workspaceId = $law
            logs = @(@{ category = 'a'; enabled = $true; retentionPolicy = @{ enabled = $true; days = 30 } }, @{ category = 'b'; enabled = $true; retentionPolicy = @{ enabled = $false; days = 0 } })
            metrics = @(@{ category = 'AllMetrics'; enabled = $true; retentionPolicy = @{ enabled = $true; days = 90 } })
        } })
        # 保持期間が無効、または0日の旧設定は、新規作成できる。
        $id.keptOff = @(@{ name = 'old-off'; properties = @{
            workspaceId = $law
            logs = @(@{ category = 'a'; enabled = $true; retentionPolicy = @{ enabled = $false; days = 30 } }, @{ category = 'b'; enabled = $true; retentionPolicy = @{ enabled = $true; days = 0 } })
        } })
        $id.multi = @(@{ name = 'old 複数'; properties = @{ workspaceId = $law; storageAccountId = '/sa'; eventHubAuthorizationRuleId = '/eh'; eventHubName = 'hub' } })
        $id.far = @($old)
        # 移行元宛てではない診断設定は、保持期間やほかの送信先があっても対象外。
        $id.other = @(@{ name = 'custom'; properties = @{ workspaceId = $elsewhere; storageAccountId = '/sa'; logs = @(@{ category = 'a'; enabled = $true; retentionPolicy = @{ enabled = $true; days = 30 } }) } })
        $id.unread = 'Fail'
        $id.world = @($old)
        "$($id.st1)/fileServices/default" = @($old)
        "$($id.st1)/blobServices/default" = @($old)
        "$($id.st1)/queueServices/default" = 'NotSupported'
        "$($id.st2)/blobServices/default" = @($old)
        "$($id.st2)/fileServices/default" = @(@{ name = 'old-file'; properties = @{ workspaceId = $law; storageAccountId = '/sa' } })
        "$($id.st2)/tableServices/default" = 'Fail'
        "$($id.st3)/blobServices/default" = @($old)
        "$($id.st3)/fileServices/default" = @($old)
        "$($id.st3)/queueServices/default" = @($old)
        "$($id.st3)/tableServices/default" = @($old)
        $id.db = @(@{ name = 'old-db'; properties = @{ workspaceId = $law.ToUpperInvariant(); marketplacePartnerId = '/partner' } })
    }
}

function Invoke-RiskTool {
    # 応答とCSVを置き、調査スクリプトを別プロセスで実行して、終了コード・画面出力・結果CSVを返す。
    param($Fixture, [string[]]$Rows)
    Set-Content $env:RISK_FIXTURE (ConvertTo-Json $Fixture -Depth 12) -Encoding utf8
    Set-Content $csvPath (@($header) + $Rows) -Encoding utf8
    Remove-Item $env:RISK_REQUESTS, $output -Recurse -Force -ErrorAction SilentlyContinue
    $null = New-Item $env:RISK_REQUESTS -ItemType Directory
    $text = (pwsh -NoProfile -File $tool -OutputDirectory $output 2>&1 | Out-String)
    @{
        ExitCode = $LASTEXITCODE
        Text = $text
        Rows = @(if (Test-Path $resultPath) { Import-Csv $resultPath -Encoding UTF8 })
        Requests = @(Get-ChildItem $env:RISK_REQUESTS -File | ForEach-Object { Get-Content $_.FullName })
    }
}

try {
    # ---
    # 1. 該当あり：取りこぼし・保持期間・ほかの送信先・保存先を作れない地域・読めないリソースを見つける。
    # ---
    $run = Invoke-RiskTool $fixture @("$subA,rg-new,lmjpea,log-new,Log,Log", 'sub-b,rg-new,lmjpeb,log-new,Storage,Log')
    Assert-RiskTest ($run.ExitCode -eq 0) "終了コードが0でない: $($run.Text)"
    $missed = @($run.Rows | Where-Object Check -eq '取りこぼし')
    Assert-RiskTest ($missed.Count -eq 2) "取りこぼしが2件でない: $($missed.Count)"
    Assert-RiskTest ("$($id.st1)/blobServices/default" -in $missed.ResourceId) 'FileStorageのBlobの旧設定を見つけていない'
    Assert-RiskTest ("$($id.st2)/fileServices/default" -in $missed.ResourceId) 'BlockBlobStorageのFileの旧設定を見つけていない'
    Assert-RiskTest (@($run.Rows | Where-Object { $_.ResourceId -like "$($id.st3)/*" }).Count -eq 0) 'StorageV2の子サービスを該当にしている'
    $kept = @($run.Rows | Where-Object Check -eq '保持期間')
    Assert-RiskTest ($kept.Count -eq 1 -and $kept[0].SettingName -eq 'old-kept') "保持期間が有効な旧設定だけを見つけていない: $($kept.SettingName -join ',')"
    Assert-RiskTest ($kept[0].Detail -like '*30・90日*') "保持期間の日数がない: $($kept[0].Detail)"
    $others = @($run.Rows | Where-Object Check -eq 'ほかの送信先')
    Assert-RiskTest ($others.Count -eq 2) "ほかの送信先が2件でない: $($others.Count)"
    Assert-RiskTest (@($others | Where-Object { $_.SettingName -eq 'old 複数' -and $_.Detail -like 'ストレージ・Event Hubへも*' }).Count -eq 1) '複数の送信先の種類がない'
    Assert-RiskTest (@($others | Where-Object { $_.ResourceId -eq $id.db -and $_.Detail -like 'パートナーへも*' }).Count -eq 1) 'Redis Enterpriseの子データベースを調べていない'
    Assert-RiskTest (@($others | Where-Object SettingName -eq 'old-file').Count -eq 0) '取りこぼす旧設定のほかの送信先を数えている'
    $regions = @($run.Rows | Where-Object Check -eq '保存先を作れない地域')
    Assert-RiskTest ($regions.Count -eq 1 -and $regions[0].ResourceId -eq $id.far -and $regions[0].Detail -like 'austriaeast*') "扱えない地域のリソースだけを見つけていない: $($regions.ResourceId -join ',')"
    $unread = @($run.Rows | Where-Object Check -eq '調査失敗')
    Assert-RiskTest ($unread.Count -eq 2 -and $id.unread -in $unread.ResourceId -and "$($id.st2)/tableServices/default" -in $unread.ResourceId) "読めないリソースを結果に残していない: $($unread.ResourceId -join ',')"
    Assert-RiskTest (@($run.Rows | Where-Object { $_.ResourceId -in @($id.plain, $id.keptOff, $id.other, $id.world) }).Count -eq 0) '該当しない設定を結果に入れている'
    Assert-RiskTest (@($run.Rows | Where-Object SubscriptionId -ne $subA).Count -eq 0) '該当のないサブスクリプションの行がある'
    Assert-RiskTest (@($run.Rows | Where-Object SubscriptionName -ne $subA).Count -eq 0) 'CSVの指定値をSubscriptionNameに入れていない'
    Assert-RiskTest ($run.Text -match "\($subA\): .*取りこぼし 2件" -and $run.Text -match "sub-b \($subB\): 該当なし") "画面の件数が違う: $($run.Text)"
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -notmatch '^Get ' }).Count -eq 0) 'GET以外を送っている'
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -match 'page=2' }).Count -eq 2) '2ページ目を読んでいない'

    # ---
    # 2. ストレージを作らない行：地域は調べず、ほかの確認は行う。
    # ---
    $scenario = 'ストレージなし'
    $run = Invoke-RiskTool $fixture @("$subA,rg-new,,log-new,None,None")
    Assert-RiskTest ($run.ExitCode -eq 0) "終了コードが0でない: $($run.Text)"
    Assert-RiskTest (@($run.Rows | Where-Object Check -eq '保存先を作れない地域').Count -eq 0) 'ストレージを作らない行で地域を調べている'
    Assert-RiskTest (@($run.Requests | Where-Object { $_ -match 'Microsoft\.Security' }).Count -eq 0) 'ストレージを作らない行でDefenderの地域を読んでいる'
    Assert-RiskTest (@($run.Rows | Where-Object Check -eq '取りこぼし').Count -eq 2) '取りこぼしを調べていない'

    # ---
    # 3. 該当なし：見出しだけのCSVを書き出す。
    # ---
    $scenario = '該当なし'
    $run = Invoke-RiskTool $fixture @('sub-b,rg-new,lmjpeb,log-new,Storage,Log')
    Assert-RiskTest ($run.ExitCode -eq 0) "終了コードが0でない: $($run.Text)"
    Assert-RiskTest ($run.Rows.Count -eq 0 -and (Get-Content $resultPath -Raw) -match '"SubscriptionId","SubscriptionName","Check","ResourceId","SettingName","Detail"') '見出しだけのCSVになっていない'

    # ---
    # 4. 一覧を読めないサブスクリプション：結果に残し、次のサブスクリプションを調べてからエラーにする。
    # ---
    $scenario = 'サブスクリプションの失敗'
    $broken = $fixture.Clone()
    $broken.FailList = @($subB)
    $run = Invoke-RiskTool $broken @('sub-b,rg-new,lmjpeb,log-new,Storage,Log', "$subA,rg-new,lmjpea,log-new,Log,Log")
    Assert-RiskTest ($run.ExitCode -ne 0 -and $run.Text -match '調べられなかったサブスクリプションがあります') "エラーにしていない: $($run.Text)"
    Assert-RiskTest (@($run.Rows | Where-Object { $_.SubscriptionId -eq $subB -and $_.Check -eq '調査失敗' -and -not $_.ResourceId }).Count -eq 1) '失敗したサブスクリプションを結果に残していない'
    Assert-RiskTest (@($run.Rows | Where-Object { $_.SubscriptionId -eq $subA -and $_.Check -eq '取りこぼし' }).Count -eq 2) '次のサブスクリプションを調べていない'

    # ---
    # 5. Defenderの地域を読めない：該当なしとせず、そのサブスクリプションを調査失敗にする。
    # ---
    $scenario = '地域の一覧なし'
    $noRegions = $fixture.Clone()
    $noRegions.SecurityTypes = @(@{ resourceType = 'pricings'; locations = @('Japan East') })
    $run = Invoke-RiskTool $noRegions @("$subA,rg-new,lmjpea,log-new,Log,Log")
    Assert-RiskTest ($run.ExitCode -ne 0) 'エラーにしていない'
    Assert-RiskTest (@($run.Rows | Where-Object { $_.Check -eq '調査失敗' -and $_.Detail -like '*地域を取得できません*' }).Count -eq 1) '地域を読めないことを結果に残していない'
    Assert-RiskTest (@($run.Rows | Where-Object Check -eq '取りこぼし').Count -eq 2) '地域以外の該当を結果に残していない'

    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    Remove-Item $scratch -Recurse -Force
}
