#Requires -Version 7.0
param([string]$Repository = (Split-Path $PSScriptRoot -Parent))
$ErrorActionPreference = 'Stop'
$checks = 0
$scenarioCount = 0
$scenario = ''
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('owner-cleanup-' + [guid]::NewGuid().ToString('N'))
$null = New-Item $scratch -ItemType Directory
$subA = '11111111-1111-1111-1111-111111111111'
$subB = '22222222-2222-2222-2222-222222222222'
$subC = '33333333-3333-3333-3333-333333333333'
$law = '/subscriptions/99999999-9999-9999-9999-999999999999/resourcegroups/rg-hub/providers/microsoft.operationalinsights/workspaces/log-source'
$hubRule = '/subscriptions/43fc6c39-e53d-449d-9871-6d66f95ed2f3/resourceGroups/rg-hub-sand-resource-01/providers/Microsoft.Insights/dataCollectionRules'

function Assert-OwnerTest {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "$script:scenario / $Message"
    }
}

# 利用者へ渡すのと同じく、ツールだけを置いたフォルダを作る。ツールの写しのparamの直後に、Azure CLIとAzureへの通信を置き換える関数を入れる。
# 診断設定・関連付け・ロックの作成・削除は応答ファイルへ書き戻し、Azureと同じく後の要求に反映する。
$source = Get-Content (Join-Path $Repository 'migration/owner_cleanup/owner_cleanup.ps1') -Raw
$folder = Join-Path $scratch 'owner_cleanup'
$null = New-Item $folder -ItemType Directory
$code = $source -replace "(?m)^(\s+WorkspaceId = )'[^']*log-hub-sand-collection-01'", "`$1'$law'"
$mocks = @'

# 試験用：Azure CLIとAzureへの通信を、ファイルに置いた応答へ置き換える。
function az {
    $fixture = Get-Content $env:OWNER_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $global:LASTEXITCODE = 0
    if ((@($args)[0..1] -join ' ') -eq 'account get-access-token') {
        return (ConvertTo-Json @{ accessToken = $fixture.Token; expires_on = '4102444800' } -Compress)
    }
    throw "想定外のaz: $args"
}
function Start-Sleep { }
function Invoke-WebRequest {
    param($Uri, $Method = 'Get', $Headers, $ContentType, $TimeoutSec, $Body, [switch]$SkipHttpErrorCheck, $OperationTimeoutSeconds)
    $fixture = Get-Content $env:OWNER_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $path = [Uri]::UnescapeDataString(([uri]$Uri).AbsolutePath)
    $line = "$Method $path"
    # 削除の前に、削除するロック・旧設定が記録にあるかを調べる。
    if ($Method -eq 'Delete' -and $path -match '^/subscriptions/([^/]+)/') {
        $recordPath = Join-Path $env:OWNER_RECORD_DIRECTORY "$($Matches[1]).json"
        if (-not (Test-Path $recordPath) -or -not ([Uri]::UnescapeDataString((Get-Content $recordPath -Raw)).Contains($path))) {
            $line += ' BEFORE-RECORD'
        }
    }
    Set-Content (Join-Path $env:OWNER_REQUESTS ([DateTime]::UtcNow.Ticks.ToString() + [guid]::NewGuid().ToString('N'))) $line
    $response = @{ StatusCode = 200; Headers = @{}; Content = '{"value":[]}' }
    $notFound = { $response.StatusCode = 404; $response.Content = '{"error":{"code":"ResourceNotFound"}}' }
    $changed = $false
    if ($path -match '^/subscriptions/([^/]+)$') {
        $response.Content = ConvertTo-Json @{ state = $fixture.States[$Matches[1]] ?? 'Enabled'; displayName = $(if ($fixture.Names) { $fixture.Names[$Matches[1]] }) ?? 'sub-app-dev-01' } -Compress
    }
    elseif ($path -match '^/subscriptions/([^/]+)/resources$') {
        $resources = @($fixture.Resources | Where-Object { $_.id -like "/subscriptions/$($Matches[1])/*" })
        if ($Uri -match 'resourceType') {
            $type = [regex]::Match([Uri]::UnescapeDataString($Uri), "resourceType eq '([^']+)'").Groups[1].Value
            $resources = @($resources | Where-Object type -eq $type)
        }
        $response.Content = ConvertTo-Json @{ value = $resources } -Depth 10 -Compress
    }
    elseif ($path -match '^/subscriptions/([^/]+)/providers/Microsoft\.Authorization/policyExemptions/log-migration-(dev|stg|prod)-') {
        # 基盤側の事前準備で作る適用除外。devの分だけを作った状態にする。
        if ($Matches[1] -in $fixture.ForbiddenSubscriptions) {
            $response.StatusCode = 403
            $response.Content = '{"error":{"code":"AuthorizationFailed"}}'
        }
        elseif ($Matches[1] -notin $fixture.ExemptionSubscriptions -or $Matches[2] -ne 'dev') { & $notFound }
        else { $response.Content = '{"properties":{}}' }
    }
    elseif ($path -match '/providers/Microsoft\.Insights/(diagnosticSettings|dataCollectionRuleAssociations)$') {
        $items = @($fixture.Settings.Values | Where-Object { $_.id.StartsWith("$path/") } | Sort-Object { $_.id })
        $list = @{ value = $items }
        # 続きのページの試験：PagedListsの一覧は1件ずつ返し、続きをnextLinkで示す。
        if ($path -in $fixture.PagedLists) {
            $index = if ($Uri -match '[?&]page=(\d+)') { [int]$Matches[1] } else { 0 }
            $list.value = @($items | Select-Object -Skip $index -First 1)
            if ($index + 1 -lt $items.Count) {
                $list.nextLink = "https://management.azure.com$($path)?api-version=2022-06-01&page=$($index + 1)"
            }
        }
        $response.Content = ConvertTo-Json $list -Depth 10 -Compress
    }
    elseif ($path -match '/providers/Microsoft\.Insights/(diagnosticSettings|dataCollectionRuleAssociations)/[^/]+$' -or
        $path -match '/providers/Microsoft\.Authorization/locks/[^/]+$') {
        $store = if ($path -match '/locks/') { 'Locks' } else { 'Settings' }
        $key = @($fixture.$store.Keys | Where-Object { $_ -eq $path })[0]
        # 読み直しの遅れの試験：削除・作成した直後のGETに、Lagの回数だけ前の内容を返す。
        $stale = $fixture.Stale[$path]
        if ($Method -eq 'Get' -and $stale -and $stale.Count -gt 0) {
            $stale.Count--
            $changed = $true
            if ($stale.Item) { $response.Content = ConvertTo-Json $stale.Item -Depth 10 -Compress } else { & $notFound }
        }
        elseif ($Method -eq 'Get') {
            if ($key) { $response.Content = ConvertTo-Json $fixture.$store[$key] -Depth 10 -Compress } else { & $notFound }
        }
        elseif ($Method -eq 'Delete') {
            if ($key -and $fixture.Lag) { $fixture.Stale[$path] = @{ Item = $fixture.$store[$key]; Count = $fixture.Lag } }
            if ($key) { $fixture.$store.Remove($key) }
            $response.Content = ''
            $changed = $true
        }
        elseif ($Method -eq 'Put' -and $store -eq 'Locks') {
            $scope = $path -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''
            if ($scope -in $fixture.MissingScopes) {
                $response.StatusCode = 404
                $response.Content = '{"error":{"code":"ParentResourceNotFound"}}'
            }
            else {
                $sent = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -AsHashtable
                if ($fixture.Lag) { $fixture.Stale[$path] = @{ Item = $(if ($key) { $fixture.Locks[$key] }); Count = $fixture.Lag } }
                $fixture.Locks[$path] = @{ id = $path; name = $path.Split('/')[-1]; type = 'Microsoft.Authorization/locks'; properties = $sent.properties }
                $response.Content = ConvertTo-Json $fixture.Locks[$path] -Depth 10 -Compress
                $changed = $true
            }
        }
        else {
            throw "想定外の書き込み: $Method $path"
        }
    }
    elseif ($path -match '^/subscriptions/([^/]+)/providers/Microsoft\.Authorization/locks$') {
        $sub = $Matches[1]
        $response.Content = ConvertTo-Json @{ value = @($fixture.Locks.Values | Where-Object { $_.id -like "/subscriptions/$sub/*" }) } -Depth 10 -Compress
    }
    elseif ($path -match '^/subscriptions/[^/]+/resourceGroups/[^/]+$') {
        if ($path -in $fixture.Groups) { $response.Content = ConvertTo-Json @{ id = $path; location = 'japaneast' } -Compress } else { & $notFound }
    }
    else {
        throw "想定外のURL: $Method $Uri"
    }
    if ($changed) {
        [IO.File]::WriteAllText($env:OWNER_FIXTURE, (ConvertTo-Json $fixture -Depth 14), [Text.UTF8Encoding]::new($false))
    }
    # 途中停止の試験：指定した種類の最初の書き込みをAzureへ反映した直後に、プロセスを終了する。
    if ($Method -ne 'Get' -and $env:OWNER_KILL -and $env:OWNER_KILL -eq $Method) {
        [Environment]::Exit(9)
    }
    [pscustomobject]$response
}
'@
$paramEnd = $code.IndexOf("`n)`n") + 3
$code = $code.Substring(0, $paramEnd) + $mocks + $code.Substring($paramEnd)
$tool = Join-Path $folder 'owner_cleanup.ps1'
[IO.File]::WriteAllText($tool, $code, [Text.UTF8Encoding]::new($true))
$output = Join-Path $scratch 'generated'
$recordDirectory = Join-Path $folder 'records'
$env:OWNER_FIXTURE = Join-Path $scratch 'fixture.json'
$env:OWNER_REQUESTS = Join-Path $scratch 'requests'
$env:OWNER_RECORD_DIRECTORY = $recordDirectory

function New-Token {
    param([string[]]$Amr)
    'h.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json @{ oid = 'me'; idtyp = 'user'; amr = $Amr } -Compress))).TrimEnd('=').Replace('+', '-').Replace('/', '_') + '.s'
}
$app = "/subscriptions/$subA/resourceGroups/rg-app"
$id = @{
    nsg1 = "$app/providers/Microsoft.Network/networkSecurityGroups/nsg1"
    nsg2 = "$app/providers/Microsoft.Network/networkSecurityGroups/nsg2"
    vm = "$app/providers/Microsoft.Compute/virtualMachines/vm1"
    storage = "$app/providers/Microsoft.Storage/storageAccounts/stapp"
    nsgB = "/subscriptions/$subB/resourceGroups/rg-b/providers/Microsoft.Network/networkSecurityGroups/nsgB"
    nsgC = "/subscriptions/$subC/resourceGroups/rg-c/providers/Microsoft.Network/networkSecurityGroups/nsgC"
}
$diag = '/providers/Microsoft.Insights/diagnosticSettings'
$assoc = '/providers/Microsoft.Insights/dataCollectionRuleAssociations'
# 旧設定：nsg1の診断設定（名前に空白と日本語）、ストレージ（FileStorage）のBlobの診断設定、VMの旧DCR2本への関連付け。
# 旧設定ではないもの：nsg1の別の送信先の診断設定、nsg2の診断設定（別の送信先）、VMの別のDCRへの関連付け。
$old = @{
    Nsg1 = "$($id.nsg1)$diag/旧 診断"
    Blob = "$($id.storage)/blobServices/default$diag/old"
    VmInsights = "$($id.vm)$assoc/vminsights"
    VmLog = "$($id.vm)$assoc/logrule"
}
$keep = @{
    Nsg1 = "$($id.nsg1)$diag/other"
    Nsg2 = "$($id.nsg2)$diag/other"
    VmOther = "$($id.vm)$assoc/other"
    NsgB = "$($id.nsgB)$diag/old"
    NsgC = "$($id.nsgC)$diag/old"
}
function New-Setting {
    param([string]$Id, [hashtable]$Properties)
    @{ id = $Id; name = $Id.Split('/')[-1]; properties = $Properties }
}
$toHub = @{ workspaceId = $law; logs = @(@{ categoryGroup = 'allLogs'; enabled = $true }) }
$toOther = @{ workspaceId = "$law-other"; logs = @(@{ categoryGroup = 'allLogs'; enabled = $true }) }
$lockPath = '/providers/Microsoft.Authorization/locks'
$lock = @{
    Group = "$app$lockPath/lock-rg"
    Vm = "$($id.vm)$lockPath/lock-vm"
    Nsg1 = "$($id.nsg1)$lockPath/lock-nsg1"
    Nsg2 = "$($id.nsg2)$lockPath/lock-nsg2"
    Note = "$app$lockPath/lock-note"
    Subscription = "/subscriptions/$subA$lockPath/lock-sub"
    Unknown = "$($id.nsgC)$lockPath/lock-unknown"
}
function New-Lock {
    param([string]$Id, [string]$Level = 'CanNotDelete', [hashtable]$Extra = @{})
    @{ id = $Id; name = $Id.Split('/')[-1]; type = 'Microsoft.Authorization/locks'; properties = @{ level = $Level } + $Extra }
}
function Reset-OwnerFixture {
    Remove-Item $recordDirectory -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $folder 'owner_cleanup_records*.zip') -ErrorAction SilentlyContinue
    $settings = @{}
    foreach ($item in @(
        (New-Setting $old.Nsg1 $toHub), (New-Setting $old.Blob $toHub), (New-Setting $keep.Nsg1 $toOther), (New-Setting $keep.Nsg2 $toOther),
        (New-Setting $old.VmInsights @{ dataCollectionRuleId = "$hubRule/dcr-hub-sand-vmInsights-01" }),
        (New-Setting $old.VmLog @{ dataCollectionRuleId = "$hubRule/logrule-hub-sand-vm-01"; description = 'VMログ' }),
        (New-Setting $keep.VmOther @{ dataCollectionRuleId = "$app/providers/Microsoft.Insights/dataCollectionRules/dcr-app" }),
        (New-Setting $keep.NsgB $toHub), (New-Setting $keep.NsgC $toHub)
    )) {
        $settings[$item.id] = $item
    }
    $script:fixture = @{
        Token = New-Token @('pwd', 'mfa')
        States = @{ $subB = 'Disabled' }
        Groups = @($app)
        ExemptionSubscriptions = @($subA, $subB)
        Resources = @(
            @{ id = $id.nsg1; type = 'Microsoft.Network/networkSecurityGroups' }
            @{ id = $id.nsg2; type = 'Microsoft.Network/networkSecurityGroups' }
            @{ id = $id.vm; type = 'Microsoft.Compute/virtualMachines' }
            @{ id = $id.storage; type = 'Microsoft.Storage/storageAccounts'; kind = 'FileStorage' }
            @{ id = $id.nsgB; type = 'Microsoft.Network/networkSecurityGroups' }
            @{ id = $id.nsgC; type = 'Microsoft.Network/networkSecurityGroups' }
        )
        Settings = $settings
        # lock-nsg2は旧設定のないリソース、lock-noteは種類がNotSpecifiedのため外さない。
        Locks = @{
            $lock.Group = New-Lock $lock.Group -Extra @{ notes = 'RGのロック' }
            $lock.Vm = New-Lock $lock.Vm -Extra @{ owners = @(@{ applicationId = 'app-1' }) }
            $lock.Nsg1 = New-Lock $lock.Nsg1 'ReadOnly'
            $lock.Nsg2 = New-Lock $lock.Nsg2
            $lock.Note = New-Lock $lock.Note 'NotSpecified'
            $lock.Subscription = New-Lock $lock.Subscription
        }
        MissingScopes = @()
        # VMの関連付け（3件）の一覧は、1件ずつ3ページに分けて返す。
        PagedLists = @("$($id.vm)$assoc")
        Lag = 0
        Stale = @{}
    }
    Save-Fixture
}
function Save-Fixture {
    [IO.File]::WriteAllText($env:OWNER_FIXTURE, (ConvertTo-Json $script:fixture -Depth 14), [Text.UTF8Encoding]::new($false))
    Remove-Item $env:OWNER_REQUESTS -Recurse -Force -ErrorAction SilentlyContinue
    $null = New-Item $env:OWNER_REQUESTS -ItemType Directory
}
function Read-Fixture {
    $script:fixture = Get-Content $env:OWNER_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
}
function Get-Requests {
    @(Get-ChildItem $env:OWNER_REQUESTS -File | Sort-Object Name | ForEach-Object { Get-Content $_.FullName })
}
function Get-Writes {
    @(Get-Requests | Where-Object { $_ -notlike 'Get *' })
}
function Invoke-Owner {
    param([string]$Action, [string[]]$SubscriptionIds = @($subA, $subB, $subC))
    $script:failed = $false
    $script:errorMessage = ''
    $csv = Join-Path $output "$($Action.ToLowerInvariant()).csv"
    Remove-Item $csv -ErrorAction SilentlyContinue
    try { $null = & $tool -Action $Action -SubscriptionIds $SubscriptionIds -OutputDirectory $output *> (Join-Path $scratch "$Action.log") }
    catch { $script:failed = $true; $script:errorMessage = $_.Exception.Message }
    $script:rows = @(if (Test-Path $csv) { Import-Csv $csv })
}
function Get-Record {
    param([string]$SubscriptionId = $subA)
    $path = Join-Path $recordDirectory "$SubscriptionId.json"
    if (Test-Path $path) { Get-Content $path -Raw | ConvertFrom-Json -AsHashtable }
}
# 別のプロセスで実行し、指定した書き込みの直後に止める。
function Invoke-OwnerKilled {
    param([string]$Action, [string]$Kill)
    $env:OWNER_KILL = $Kill
    try { $null = & pwsh -NoProfile -File $tool -Action $Action -SubscriptionIds $subA -OutputDirectory $output *> (Join-Path $scratch "$Action-killed.log") }
    finally { Remove-Item env:OWNER_KILL }
    $LASTEXITCODE
}
function Get-OldIds {
    Read-Fixture
    @($old.Values | Where-Object { $fixture.Settings.ContainsKey($_) })
}

try {
    # ---
    # 単独で動くこと：ほかのファイルを読み込まず、移行スクリプトと同じ関数・設定値を持つ。出力先を省略すると、ツールのフォルダへ出す。
    # ---
    $scenario = '単独で動く'
    $scenarioCount++
    $toolAst = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
    $commonPath = Join-Path $Repository 'migration/common.ps1'
    $commonAst = [Management.Automation.Language.Parser]::ParseFile($commonPath, [ref]$null, [ref]$null)
    $dotSourced = @($toolAst.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.InvocationOperator -eq 'Dot' }, $true))
    Assert-OwnerTest ($dotSourced.Count -eq 0 -and $source -notmatch '\.\./') 'ほかのファイルを読み込んでいます。'
    $toolFunctions = @($toolAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false))
    Assert-OwnerTest (($toolFunctions.Name -join ',') -eq 'Invoke-ArmRequest,Test-Configuration,Get-WritableBody') "関数が想定と違います: $($toolFunctions.Name -join ',')"
    foreach ($function in $toolFunctions) {
        $original = $commonAst.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $function.Name }, $false)
        Assert-OwnerTest ($original -and $original.Extent.Text -ceq $function.Extent.Text) "移行スクリプトと関数が違います: $($function.Name)"
    }
    # 環境ごとの旧DCR・割り当てと、移行スクリプトで指定中の環境の移行元が、移行スクリプトと同じか確かめる。
    $read = {
        param($Path, [string[]]$Names)
        $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $assigned = @{}
        foreach ($name in $Names) {
            $statement = $ast.Find({ param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and "$($node.Left)" -eq "`$$name" }.GetNewClosure(), $false)
            $assigned[$name] = Invoke-Expression $statement.Right.Extent.Text
        }
        $assigned
    }
    $canonical = & $read $commonPath @('targetWorkspaceId', 'environment', 'environmentSettings')
    $embedded = (& $read (Join-Path $Repository 'migration/owner_cleanup/owner_cleanup.ps1') @('environmentSettings')).environmentSettings
    Assert-OwnerTest ($embedded[$canonical.environment].WorkspaceId -eq $canonical.targetWorkspaceId) '移行元が移行スクリプトと違います。'
    foreach ($name in @('prod', 'stg', 'dev')) {
        foreach ($key in @('HubSubscriptionId', 'ResourceGroup', 'DcrNames', 'Assignments')) {
            Assert-OwnerTest ((@($embedded[$name].$key) -join ',') -ceq (@($canonical.environmentSettings[$name].$key) -join ',')) "設定値が移行スクリプトと違います: $name $key"
        }
    }
    Reset-OwnerFixture
    try { $null = & $tool -Action Check -SubscriptionIds $subA *> (Join-Path $scratch 'default-output.log') } catch { }
    Assert-OwnerTest (Test-Path (Join-Path $folder 'results/check.csv')) '出力先を省略したとき、ツールのフォルダへ出していません。'

    # ---
    # 確認：旧設定（旧LAW宛ての診断設定、旧DCRの関連付け）だけをNGにし、他の送信先・DCRの設定は数えない。Azureへは読み取りだけ。
    # ---
    $scenario = '確認'
    $scenarioCount++
    Reset-OwnerFixture
    Invoke-Owner 'Check' $subA
    $ng = @($rows | Where-Object Result -eq 'NG' | ForEach-Object { [Uri]::UnescapeDataString($_.Id) } | Sort-Object)
    Assert-OwnerTest ($failed -and ($ng -join ',') -eq (@($old.Values | Sort-Object) -join ',')) "旧設定の数え方が違います: $($ng -join ', ')"
    Assert-OwnerTest ((Get-Writes).Count -eq 0) '確認で書き込んでいます。'

    # ---
    # ロックが残ったまま削除：旧設定に効くロックがあれば、1件も削除しない。
    # ---
    $scenario = 'ロックが残ったまま削除'
    $scenarioCount++
    Save-Fixture
    Invoke-Owner 'Delete' $subA
    Assert-OwnerTest ($failed -and @($rows | Where-Object Result -eq 'NG').Detail -match '先にRemove') 'ロックがあるのに止めていないか、Removeを案内していません。'
    Assert-OwnerTest ((Get-Writes).Count -eq 0 -and (Get-OldIds).Count -eq 4) 'ロックがあるのに削除しています。'

    # ---
    # 外す：記録してから、旧設定とその親の削除ロック・読み取り専用ロックだけを外す。
    # 無効なサブスクリプション（subB）と、適用除外のないサブスクリプション（subC）は、1件も外さない。
    # ---
    $scenario = '外す'
    $scenarioCount++
    $fixture.Locks[$lock.Unknown] = New-Lock $lock.Unknown
    $fixture.Lag = 2
    Save-Fixture
    Invoke-Owner 'Remove'
    Read-Fixture
    $removed = @($rows | Where-Object { $_.SubscriptionId -eq $subA -and $_.Result -eq 'OK' } | ForEach-Object { $_.Id.Split('/')[-1] } | Sort-Object)
    Assert-OwnerTest ($failed -and ($removed -join ',') -eq 'lock-nsg1,lock-rg,lock-sub,lock-vm') "外したロックが違います: $($removed -join ',')"
    Assert-OwnerTest ($fixture.Locks.ContainsKey($lock.Nsg2) -and $fixture.Locks.ContainsKey($lock.Note) -and $fixture.Locks.ContainsKey($lock.Unknown)) '対象外のロックを外しています。'
    Assert-OwnerTest (@($rows | Where-Object { $_.Id -like '*lock-sub' }).Detail -match 'サブスクリプション全体') 'サブスクリプション全体のロックを警告していません。'
    Assert-OwnerTest (@($rows | Where-Object { $_.SubscriptionId -eq $subB -and $_.Result -eq 'NG' }).Detail -match '有効ではありません') '無効なサブスクリプションを止めていません。'
    Assert-OwnerTest (@($rows | Where-Object { $_.SubscriptionId -eq $subC -and $_.Result -eq 'NG' }).Detail -match '事前準備') '適用除外がないのに止めていません。'
    Assert-OwnerTest (@(Get-Writes | Where-Object { $_ -match "/subscriptions/($subB|$subC)/" }).Count -eq 0) '止めたサブスクリプションへ書き込んでいます。'
    Assert-OwnerTest (@(Get-Requests | Where-Object { $_ -like '*BEFORE-RECORD' }).Count -eq 0) '記録する前にロックを外しています。'
    Assert-OwnerTest (@(Get-Requests | Where-Object { $_ -eq "Get $($lock.Vm)" }).Count -eq 3) '外した後に、無くなるまで読み直していません。'
    $record = Get-Record
    Assert-OwnerTest ($record.Locks.Count -eq 4 -and @($record.Locks | Where-Object Id -eq $lock.Group).Body.properties.notes -eq 'RGのロック' -and
        @($record.Locks | Where-Object Id -eq $lock.Vm).Body.properties.owners[0].applicationId -eq 'app-1') 'ロックの定義を記録していません。'
    Assert-OwnerTest (-not (Get-Record $subB) -and -not (Get-Record $subC)) '止めたサブスクリプションの記録を作っています。'
    Assert-OwnerTest (@(Get-Writes | Where-Object { $_ -match '/(diagnosticSettings|dataCollectionRuleAssociations)/' }).Count -eq 0) 'Removeで旧設定を削除しています。'

    # ---
    # 削除：記録してから、旧DCRの関連付け、旧診断設定の順に削除する。他の送信先・DCRの設定は残す。
    # 削除した直後に削除前の内容が返っても、読み直して無くなったことを確かめる。
    # ---
    $scenario = '削除'
    $scenarioCount++
    $fixture.Lag = 2
    Save-Fixture
    Invoke-Owner 'Delete' $subA
    Assert-OwnerTest (-not $failed) "削除できません: $errorMessage"
    Assert-OwnerTest ((Get-OldIds).Count -eq 0) '旧設定が残っています。'
    Assert-OwnerTest (@($keep.Values | Where-Object { $fixture.Settings.ContainsKey($_) }).Count -eq 5) '旧設定ではない設定を削除しています。'
    $deletes = @(Get-Writes | Where-Object { $_ -like 'Delete *' })
    Assert-OwnerTest ($deletes.Count -eq 4 -and $deletes[0] -match 'dataCollectionRuleAssociations' -and $deletes[1] -match 'dataCollectionRuleAssociations' -and $deletes[3] -match 'diagnosticSettings') "削除の順番が違います: $($deletes -join ' / ')"
    Assert-OwnerTest (@(Get-Requests | Where-Object { $_ -like '*BEFORE-RECORD' }).Count -eq 0) '記録する前に削除しています。'
    Assert-OwnerTest (@(Get-Requests | Where-Object { $_ -eq "Get $($old.VmLog)" }).Count -eq 3) '削除した後に、無くなるまで読み直していません。'
    $record = Get-Record
    $savedLog = @($record.OldSettings | Where-Object Id -eq $old.VmLog)
    Assert-OwnerTest ($record.OldSettings.Count -eq 4 -and $savedLog.Body.properties.description -eq 'VMログ' -and $record.Locks.Count -eq 4) '削除した旧設定の値を記録していません。'
    Save-Fixture
    Invoke-Owner 'Delete' $subA
    Assert-OwnerTest (-not $failed -and (Get-Writes).Count -eq 0 -and $rows[0].Detail -match '旧設定なし') 'もう一度実行すると書き込んでいます。'

    # ---
    # 外したままの確認と、戻す：外したロックを記録した定義（メモ・所有者を含む）で作り直す。戻したら記録をrestored/へ移す。
    # ---
    $scenario = '戻す'
    $scenarioCount++
    $fixture.Lag = 0
    Save-Fixture
    Invoke-Owner 'Check' $subA
    Assert-OwnerTest ($failed -and @($rows | Where-Object { $_.Result -eq 'NG' -and $_.Detail -match '外したまま' }).Count -eq 4) '外したままのロックをNGにしていません。'
    $fixture.Lag = 2
    Save-Fixture
    Invoke-Owner 'Restore' $subA
    Read-Fixture
    Assert-OwnerTest (-not $failed -and @($rows | Where-Object Result -eq 'OK').Count -eq 4) "戻せません: $errorMessage"
    Assert-OwnerTest ($fixture.Locks[$lock.Group].properties.notes -eq 'RGのロック' -and $fixture.Locks[$lock.Vm].properties.owners[0].applicationId -eq 'app-1' -and $fixture.Locks[$lock.Nsg1].properties.level -eq 'ReadOnly') '記録した定義で戻していません。'
    Assert-OwnerTest (-not (Get-Record) -and @(Get-ChildItem (Join-Path $recordDirectory 'restored') -Filter "$subA-*.json").Count -eq 1) '戻した後に記録を移していません。'
    $fixture.Lag = 0
    Save-Fixture
    Invoke-Owner 'Check' $subA
    Assert-OwnerTest (-not $failed -and $rows[0].Result -eq 'OK') '戻した後の確認がOKになりません。'
    # 戻し終えた後にもう一度Restoreしても、NGにせず、Azureへ書き込まない。戻した記録もない場合はNGにする。
    Save-Fixture
    Invoke-Owner 'Restore' $subA
    Assert-OwnerTest (-not $failed -and $rows[0].Detail -match '戻し済み' -and (Get-Writes).Count -eq 0) '戻し終えた後のRestoreが、NGになるか、書き込んでいます。'
    Remove-Item $recordDirectory -Recurse -Force
    Invoke-Owner 'Restore' $subA
    Assert-OwnerTest ($failed -and $rows[0].Detail -match '記録がありません' -and (Get-Writes).Count -eq 0) '記録がないのに戻しています。'
    # 戻す前に適用除外が消えても、記録の環境で戻せる。
    Reset-OwnerFixture
    Invoke-Owner 'Remove' $subA
    $fixture.ExemptionSubscriptions = @()
    Save-Fixture
    Invoke-Owner 'Restore' $subA
    Read-Fixture
    Assert-OwnerTest (-not $failed -and $fixture.Locks.ContainsKey($lock.Vm) -and $fixture.Locks.ContainsKey($lock.Group)) "適用除外が消えた後に戻せません: $errorMessage"

    # ---
    # 途中停止：1件目のロックを外した直後に止まっても、再実行で残りを外し、最初に記録した定義で戻せる。
    # 旧設定を1件削除した直後に止まっても、再実行で残りを削除する。
    # ---
    $scenario = '途中停止'
    $scenarioCount++
    Reset-OwnerFixture
    $exit = Invoke-OwnerKilled 'Remove' 'Delete'
    Read-Fixture
    Assert-OwnerTest ($exit -eq 9 -and (Get-Record).Locks.Count -eq 4 -and @($fixture.Locks.Keys | Where-Object { $_ -in @($lock.Group, $lock.Vm, $lock.Nsg1, $lock.Subscription) }).Count -eq 3) '1件目を外した直後に止められません。'
    Save-Fixture
    Invoke-Owner 'Remove' $subA
    Read-Fixture
    Assert-OwnerTest (-not $failed -and @($fixture.Locks.Keys | Where-Object { $_ -in @($lock.Group, $lock.Vm, $lock.Nsg1, $lock.Subscription) }).Count -eq 0 -and (Get-Record).Locks.Count -eq 4) '再実行で残りを外せません。'
    $exit = Invoke-OwnerKilled 'Delete' 'Delete'
    Assert-OwnerTest ($exit -eq 9 -and (Get-OldIds).Count -eq 3) '1件目を削除した直後に止められません。'
    Save-Fixture
    Invoke-Owner 'Delete' $subA
    Assert-OwnerTest (-not $failed -and (Get-OldIds).Count -eq 0 -and (Get-Record).OldSettings.Count -eq 4) '再実行で残りを削除できません。'
    Invoke-Owner 'Restore' $subA
    Read-Fixture
    Assert-OwnerTest (-not $failed -and @($fixture.Locks.Keys | Where-Object { $_ -in @($lock.Group, $lock.Vm, $lock.Nsg1, $lock.Subscription) }).Count -eq 4) '途中で止まった後に、すべて戻せません。'

    # ---
    # セッション切れ：ロックを外した後にツールのフォルダの記録が消えても、ダウンロードしたzipを置けば、削除して戻せる。
    # zipは、ブラウザーが付けた名前（owner_cleanup_records (1).zip）のままでよい。Checkはzipを書き換えない。
    # 戻し終えたらzipを残さない。外したロックがなければ、ダウンロードを案内しない。
    # ---
    $scenario = 'セッション切れ'
    $scenarioCount++
    Reset-OwnerFixture
    Invoke-Owner 'Remove' $subA
    $archive = Join-Path $folder 'owner_cleanup_records.zip'
    Assert-OwnerTest (-not $failed -and (Test-Path $archive) -and (Get-Content (Join-Path $scratch 'Remove.log') -Raw) -match 'ダウンロード') 'ロックを外した後に、記録のzipとダウンロードの案内がありません。'
    $download = Join-Path $scratch 'download.zip'
    Copy-Item $archive $download
    Remove-Item $recordDirectory, $archive -Recurse -Force
    Invoke-Owner 'Restore' $subA
    Assert-OwnerTest ($failed -and $rows[0].Detail -match '記録がありません') '記録もzipもないのに戻しています。'
    $renamed = Join-Path $folder 'owner_cleanup_records (1).zip'
    Copy-Item $download $renamed
    Invoke-Owner 'Check' $subA
    Assert-OwnerTest ($failed -and @($rows | Where-Object { $_.Detail -match '外したまま' }).Count -eq 4) 'アップロードしたzipから、外したままのロックを検出していません。'
    Assert-OwnerTest ((Test-Path $renamed) -and -not (Test-Path $archive)) 'Checkがzipを書き換えています。'
    Invoke-Owner 'Delete' $subA
    Assert-OwnerTest (-not $failed -and (Get-OldIds).Count -eq 0) "アップロードしたzipの記録で削除できません: $errorMessage"
    Assert-OwnerTest ((Test-Path $archive) -and -not (Test-Path $renamed) -and (Get-Content (Join-Path $scratch 'Delete.log') -Raw) -notmatch 'ダウンロード') 'Deleteの後に、zipを1つにまとめ直していません。'
    Invoke-Owner 'Restore' $subA
    Read-Fixture
    Assert-OwnerTest (-not $failed -and @($fixture.Locks.Keys | Where-Object { $_ -in @($lock.Group, $lock.Vm, $lock.Nsg1, $lock.Subscription) }).Count -eq 4 -and
        $fixture.Locks[$lock.Group].properties.notes -eq 'RGのロック') "アップロードしたzipの記録で戻せません: $errorMessage"
    Assert-OwnerTest (-not (Test-Path $archive)) '戻し終えた後にzipが残っています。'
    Reset-OwnerFixture
    $fixture.Locks = @{}
    Save-Fixture
    Invoke-Owner 'Remove' $subA
    Assert-OwnerTest (-not $failed -and (Get-Content (Join-Path $scratch 'Remove.log') -Raw) -notmatch 'ダウンロード') '外したロックがないのに、ダウンロードを案内しています。'

    # ---
    # 作業中の変化：別の値で付け直されたロックは上書きせずNGにして記録を残す。ロックの場所が削除されていれば飛ばす。
    # ---
    $scenario = '作業中の変化'
    $scenarioCount++
    Reset-OwnerFixture
    Invoke-Owner 'Remove' $subA
    Read-Fixture
    $fixture.Locks[$lock.Group] = New-Lock $lock.Group 'ReadOnly'
    $fixture.MissingScopes = @($id.vm)
    $fixture.Resources = @($fixture.Resources | Where-Object id -ne $id.vm)
    Save-Fixture
    Invoke-Owner 'Restore' $subA
    Read-Fixture
    Assert-OwnerTest ($failed -and @($rows | Where-Object Id -eq $lock.Group).Result -eq 'NG' -and $fixture.Locks[$lock.Group].properties.level -eq 'ReadOnly') '別の値のロックを上書きしています。'
    Assert-OwnerTest (@($rows | Where-Object Id -eq $lock.Vm).Result -eq 'SKIP' -and $fixture.Locks.ContainsKey($lock.Nsg1)) '削除された場所のロックを飛ばしていないか、他を戻していません。'
    Assert-OwnerTest ((Get-Record).Locks.Count -eq 4) 'NGが残るのに記録を移しています。'

    # ---
    # 止める条件：種類を確認できないロック、MFAのないトークン、誤ったSub IDの指定では、書き込まない。
    # ---
    $scenario = '止める条件'
    $scenarioCount++
    Reset-OwnerFixture
    $fixture.Locks[$lock.Vm].properties.level = 'Unknown'
    Save-Fixture
    Invoke-Owner 'Remove' $subA
    Assert-OwnerTest ($failed -and $rows[0].Detail -match '種類を確認できない' -and (Get-Writes).Count -eq 0 -and -not (Get-Record)) '種類を確認できないロックで止めていません。'
    # サブスクリプション名の環境名で環境を決める。sandはdevとして扱う。環境名がない・2つある場合は止める。
    Reset-OwnerFixture
    $fixture.Names = @{ $subA = 'SANDBOX-app-01' }
    Save-Fixture
    Invoke-Owner 'Check' $subA
    Assert-OwnerTest (@($rows | Where-Object Result -eq 'NG').Count -eq $old.Count -and $rows[0].Detail -match '旧設定が残っている') 'sandの名前をdevとして扱っていません。'
    foreach ($name in @('sub-app-01', 'sub-app-stg-dev-01')) {
        $fixture.Names = @{ $subA = $name }
        Save-Fixture
        foreach ($action in @('Check', 'Remove', 'Delete')) {
            Invoke-Owner $action $subA
            Assert-OwnerTest ($failed -and $rows[0].Detail -match '環境（prod・stg・dev）を判断できません' -and (Get-Writes).Count -eq 0) "名前（$name）から環境を決められないのに$action を止めていません。"
        }
    }
    # 名前がstgなら、stgの適用除外を確かめる。devの分しかないため止める。
    $fixture.Names = @{ $subA = 'sub-app-stg-01' }
    Save-Fixture
    Invoke-Owner 'Remove' $subA
    Assert-OwnerTest ($failed -and $rows[0].Detail -match 'log-migration-stg-' -and (Get-Writes).Count -eq 0) 'stgの適用除外を確かめていません。'
    Reset-OwnerFixture
    $fixture.ForbiddenSubscriptions = @($subA)
    Save-Fixture
    foreach ($action in @('Remove', 'Delete')) {
        Invoke-Owner $action $subA
        Assert-OwnerTest ($failed -and $rows[0].Detail -match '閲覧者以上の権限' -and (Get-Writes).Count -eq 0) "適用除外を読めないのに$action を止めていません。"
    }
    Reset-OwnerFixture
    $fixture.Token = New-Token @('pwd')
    Save-Fixture
    foreach ($action in @('Remove', 'Delete', 'Restore')) {
        Invoke-Owner $action $subA
        Assert-OwnerTest ($failed -and $rows[0].Detail -match 'MFA') "MFAがないのに$action を止めていません。"
    }
    Assert-OwnerTest ((Get-Writes).Count -eq 0) 'MFAがないのに書き込んでいます。'
    foreach ($selection in @(, @('not-a-sub')), @(, @($subA, $subA))) {
        Save-Fixture
        Invoke-Owner 'Remove' $selection[0]
        Assert-OwnerTest ($failed -and $errorMessage -match '重複なく' -and (Get-Requests).Count -eq 0) "誤ったSub IDの指定で止めていません: $($selection[0] -join ',')"
    }
    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    if (-not $env:OWNER_KEEP) { Remove-Item $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}
