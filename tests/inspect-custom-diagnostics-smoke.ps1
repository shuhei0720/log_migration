#Requires -Version 7.0
param([string]$Repository = (Split-Path $PSScriptRoot -Parent))
$ErrorActionPreference = 'Stop'
$checks = 0
$scenarioCount = 5
$scenario = '正常'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('inspect-custom-' + [guid]::NewGuid().ToString('N'))
$null = New-Item $scratch -ItemType Directory
$subA = '11111111-1111-1111-1111-111111111111'
$subB = '22222222-2222-2222-2222-222222222222'
$law = '/subscriptions/99999999-9999-9999-9999-999999999999/resourcegroups/rg-hub/providers/microsoft.operationalinsights/workspaces/log-source'

function Assert-InspectTest {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "$script:scenario / $Message"
    }
}

# 試験用の作業フォルダを作る。common.ps1の写しの末尾に、Azure CLIとAzureへの通信を置き換える関数を加える。
# 並列処理の各実行空間でも同じ応答を返すよう、応答はファイルから読み、要求は1件ずつファイルに残す。
$root = Join-Path $scratch 'repo'
$null = New-Item (Join-Path $root 'migration'), (Join-Path $root 'tools/survey') -ItemType Directory
Copy-Item (Join-Path $Repository 'tools/survey/inspect_custom_diagnostics.ps1') (Join-Path $root 'tools/survey')
$common = (Get-Content (Join-Path $Repository 'migration/common.ps1') -Raw) -replace "(?m)^\`$targetWorkspaceId = '[^']*'", "`$targetWorkspaceId = '$law'"
$mocks = @'

# 試験用：Azure CLIとAzureへの通信を、ファイルに置いた応答へ置き換える。
function az {
    $fixture = Get-Content $env:INSPECT_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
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
function Invoke-WebRequest {
    param($Uri, $Method = 'Get', $Headers, $ContentType, $TimeoutSec, $Body, [switch]$SkipHttpErrorCheck, $OperationTimeoutSeconds)
    Set-Content (Join-Path $env:INSPECT_REQUESTS ([guid]::NewGuid().ToString('N'))) "$Method $Uri"
    $fixture = Get-Content $env:INSPECT_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $path = [Uri]::UnescapeDataString(([uri]$Uri).AbsolutePath)
    $response = @{ StatusCode = 200; Headers = @{}; Content = '{"value":[]}' }
    if ($path -match '^/subscriptions/([^/]+)/resources$') {
        $pages = $fixture.Resources[$Matches[1]]
        if ($fixture.FailList) {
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
[IO.File]::WriteAllText((Join-Path $root 'migration/common.ps1'), $common + $mocks, [Text.UTF8Encoding]::new($true))
$tool = Join-Path $root 'tools/survey/inspect_custom_diagnostics.ps1'
$output = Join-Path $scratch 'generated'
$env:INSPECT_FIXTURE = Join-Path $scratch 'fixture.json'
$env:INSPECT_REQUESTS = Join-Path $scratch 'requests'

# 応答を作る。旧設定は移行元宛て、custom*は独自の診断設定、setByAzurePlatformTeamは移行で作る新設定。
$group = "/subscriptions/$subA/resourceGroups/rg-app"
$id = @{}
foreach ($name in @('nsg1', 'nsg2', 'nsg3', 'kv4', 'sql5', 'nsg7', 'nsg8')) {
    $id[$name] = "$group/providers/Microsoft.Network/networkSecurityGroups/$name"
}
$id.st6 = "$group/providers/Microsoft.Storage/storageAccounts/st6"
$id.st10 = "$group/providers/Microsoft.Storage/storageAccounts/st10"
$id.redis9 = "$group/providers/Microsoft.Cache/redisEnterprise/redis9"
$id.db9 = "$($id.redis9)/databases/default"
$old = @{ name = 'old'; properties = @{ workspaceId = $law } }
function New-Setting {
    param([string]$Name, [string]$Property, [string]$Value)
    @{ name = $Name; properties = @{ $Property = $Value } }
}
$fixture = @{
    FailList = $false
    Accounts = @(
        @{ id = $subA; name = '検証サブ "A"' }
        @{ id = $subB; name = 'empty-sub' }
        @{ id = '33333333-3333-3333-3333-333333333333'; name = 'dup' }
        @{ id = '44444444-4444-4444-4444-444444444444'; name = 'DUP' }
    )
    Resources = @{
        $subA = @(
            @(
                @{ id = $id.nsg1; type = 'Microsoft.Network/networkSecurityGroups' }
                @{ id = $id.nsg2; type = 'Microsoft.Network/networkSecurityGroups' }
                @{ id = $id.nsg3; type = 'Microsoft.Network/networkSecurityGroups' }
                @{ id = $id.kv4; type = 'Microsoft.KeyVault/vaults' }
                @{ id = $id.sql5; type = 'Microsoft.Sql/servers' }
            ),
            @(
                @{ id = $id.st6; type = 'Microsoft.Storage/storageAccounts'; kind = 'StorageV2' }
                @{ id = $id.nsg7; type = 'Microsoft.Network/networkSecurityGroups' }
                @{ id = $id.nsg8; type = 'Microsoft.Network/networkSecurityGroups' }
                @{ id = $id.redis9; type = 'Microsoft.Cache/redisEnterprise' }
                @{ id = $id.st10; type = 'Microsoft.Storage/storageAccounts'; kind = 'BlockBlobStorage' }
            )
        )
        $subB = @(@(@{ id = "/subscriptions/$subB/resourceGroups/rg/providers/Microsoft.Network/networkSecurityGroups/only"; type = 'Microsoft.Network/networkSecurityGroups' }), @())
    }
    Databases = @{ $id.redis9 = @($id.db9) }
    Settings = @{
        $id.nsg1 = @($old, (New-Setting 'customLaw' workspaceId '/subscriptions/x/resourceGroups/r/providers/Microsoft.OperationalInsights/workspaces/other'), (New-Setting 'customSt' storageAccountId '/subscriptions/x/resourceGroups/r/providers/Microsoft.Storage/storageAccounts/other'))
        $id.nsg2 = @(@{ name = 'old'; properties = @{ workspaceId = $law.ToUpperInvariant() } })
        $id.nsg3 = @($old, (New-Setting 'setByAzurePlatformTeam' workspaceId '/subscriptions/x/resourceGroups/r/providers/Microsoft.OperationalInsights/workspaces/new'))
        $id.kv4 = @($old, (New-Setting 'customEh' eventHubAuthorizationRuleId '/subscriptions/x/resourceGroups/r/providers/Microsoft.EventHub/namespaces/ns/authorizationrules/RootManageSharedAccessKey'))
        $id.sql5 = @($old, (New-Setting 'customPartner' marketplacePartnerId '/subscriptions/x/resourceGroups/r/providers/Microsoft.Datadog/monitors/dd'))
        $id.st6 = @($old)
        "$($id.st6)/blobServices/default" = @($old, (New-Setting 'customSt' storageAccountId '/subscriptions/x/resourceGroups/r/providers/Microsoft.Storage/storageAccounts/other'))
        "$($id.st6)/fileServices/default" = 'NotSupported'
        "$($id.st6)/tableServices/default" = 'Fail'
        $id.nsg7 = @((New-Setting 'customLaw' workspaceId '/subscriptions/x/resourceGroups/r/providers/Microsoft.OperationalInsights/workspaces/other'))
        $id.nsg8 = @(@{ name = 'old'; properties = @{ workspaceId = $law; storageAccountId = '/subscriptions/x/resourceGroups/r/providers/Microsoft.Storage/storageAccounts/also' } })
        $id.db9 = @($old, (New-Setting 'customLaw' workspaceId '/subscriptions/x/resourceGroups/r/providers/Microsoft.OperationalInsights/workspaces/other'))
    }
}
function Save-Fixture {
    [IO.File]::WriteAllText($env:INSPECT_FIXTURE, (ConvertTo-Json $script:fixture -Depth 12), [Text.UTF8Encoding]::new($false))
    Remove-Item $env:INSPECT_REQUESTS -Recurse -Force -ErrorAction SilentlyContinue
    $null = New-Item $env:INSPECT_REQUESTS -ItemType Directory
}
function Get-Requests {
    @(Get-ChildItem $env:INSPECT_REQUESTS -File | ForEach-Object { Get-Content $_.FullName })
}

try {
    # 名前で指定する。移行対象9件のうち独自の設定があるのは5件。種類はLog Analytics・ストレージが2件、Event Hub・パートナーが1件。
    Save-Fixture
    & $tool -Subscription '検証サブ "A"' -OutputDirectory $output *> (Join-Path $scratch 'normal.log')
    $log = Get-Content (Join-Path $scratch 'normal.log') -Raw
    Assert-InspectTest ($log -match '移行対象のリソース: 9件') '移行対象の数が違います。旧設定がないリソースを含めたか、大文字の移行元を見落としています。'
    Assert-InspectTest ($log -match '独自の診断設定があるリソース: 5件 \(55\.6%\)') '独自の診断設定があるリソースの数か割合が違います。'
    Assert-InspectTest ($log -match 'うちLog Analyticsへ送る: 2件 \(22\.2%\)' -and $log -match 'うちストレージへ送る: 2件 \(22\.2%\)') 'Log Analytics・ストレージの数か割合が違います。1リソースで2種類なら両方に数えます。'
    Assert-InspectTest ($log -match 'うちEvent Hubへ送る: 1件 \(11\.1%\)' -and $log -match 'うちパートナーへ送る: 1件 \(11\.1%\)') 'Event Hub・パートナーの数か割合が違います。'
    $csvPath = Join-Path $output "no_custom_diagnostics_$subA.csv"
    $expected = @($id.nsg2, $id.nsg3, $id.nsg8, $id.st6) | Sort-Object
    Assert-InspectTest ((@(Import-Csv $csvPath).ResourceId -join ',') -ceq ($expected -join ',')) '独自の診断設定がないリソースの一覧が違います。新設定・旧設定内の別送り先は独自に数えません。'
    Assert-InspectTest ((([IO.File]::ReadAllBytes($csvPath))[0..2] -join ',') -eq '239,187,191') 'CSVがUTF-8 BOM付きではありません。'
    Assert-InspectTest ($log -match [regex]::Escape("読めませんでした: $($id.st6)/tableServices/default") -and $log -match '読めなかったリソースが1件') '読めなかったリソースを警告していません。'
    Assert-InspectTest ($log -notmatch 'fileServices') '診断非対応のリソースを失敗として扱っています。'
    $requests = Get-Requests
    Assert-InspectTest (@($requests | Where-Object { $_ -notmatch '^Get ' }).Count -eq 0) 'GET以外の要求があります。'
    Assert-InspectTest (@($requests | Where-Object { $_ -match 'page=2' }).Count -eq 1) 'リソース一覧の2ページ目を読んでいません。'
    Assert-InspectTest (@($requests | Where-Object { $_ -match [regex]::Escape("$($id.db9)/providers") }).Count -eq 1) 'Redis Enterpriseの子データベースを調べていません。'
    Assert-InspectTest (@($requests | Where-Object { $_ -match 'st10/(fileServices|queueServices|tableServices)' }).Count -eq 0 -and @($requests | Where-Object { $_ -match 'st10/blobServices' }).Count -eq 1) 'ストレージの種類に合わせて子サービスを選んでいません。'
    Assert-InspectTest (@($requests | Where-Object { $_ -match '/diagnosticSettings' }).Count -eq 16) '診断設定を調べた件数が移行と違います。'

    # IDで指定しても、同じ結果になる。
    $scenario = 'IDで指定'
    $hash = (Get-FileHash $csvPath).Hash
    Remove-Item $csvPath
    Save-Fixture
    & $tool -Subscription " $subA " -OutputDirectory $output *> (Join-Path $scratch 'id.log')
    Assert-InspectTest ((Get-FileHash $csvPath).Hash -eq $hash) 'IDで指定した結果が名前で指定した結果と違います。'

    # 移行対象がなければ、割合は「-」にし、見出しだけのCSVを作る。
    $scenario = '移行対象なし'
    Save-Fixture
    & $tool -Subscription 'empty-sub' -OutputDirectory $output *> (Join-Path $scratch 'empty.log')
    $log = Get-Content (Join-Path $scratch 'empty.log') -Raw
    Assert-InspectTest ($log -match '移行対象のリソース: 0件' -and $log -match '独自の診断設定があるリソース: 0件 \(-\)') '移行対象がない場合の表示が違います。'
    $emptyPath = Join-Path $output "no_custom_diagnostics_$subB.csv"
    Assert-InspectTest (@(Import-Csv $emptyPath).Count -eq 0 -and (Get-Content $emptyPath -TotalCount 1) -ceq '"ResourceId"') '0件のCSVが見出しだけになっていません。'

    # 名前が重複していれば、Azureへ要求せずに止める。
    $scenario = '特定できない名前'
    foreach ($name in @('dup', 'none')) {
        Save-Fixture
        $failed = $false
        try { & $tool -Subscription $name -OutputDirectory $output *> (Join-Path $scratch 'ambiguous.log') }
        catch { $failed = $_.Exception.Message -match '一意に特定できません' }
        Assert-InspectTest $failed "$name : サブスクリプションを特定できないのに止めていません。"
        Assert-InspectTest ((Get-Requests).Count -eq 0) "$name : 止める前にAzureへ要求しています。"
    }

    # リソース一覧を読めなければ止め、CSVを書き出さない。
    $scenario = '一覧の取得失敗'
    $fixture.FailList = $true
    Remove-Item $csvPath
    Save-Fixture
    $failed = $false
    try { & $tool -Subscription $subA -OutputDirectory $output *> (Join-Path $scratch 'list.log') }
    catch { $failed = $true }
    Assert-InspectTest $failed 'リソース一覧の取得失敗を成功として扱っています。'
    Assert-InspectTest (-not (Test-Path $csvPath)) '取得失敗時にCSVを書き出しています。'
    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    Remove-Item $scratch -Recurse -Force
    Remove-Item Env:INSPECT_FIXTURE, Env:INSPECT_REQUESTS -ErrorAction SilentlyContinue
}
