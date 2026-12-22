#Requires -Version 7.0
param([string]$Repository = (Split-Path $PSScriptRoot -Parent))
$ErrorActionPreference = 'Stop'
$checks = 0
$scenarioCount = 12
$scenario = '外す'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('migration-locks-' + [guid]::NewGuid().ToString('N'))
$null = New-Item $scratch -ItemType Directory
$subA = '11111111-1111-1111-1111-111111111111'
$subB = '22222222-2222-2222-2222-222222222222'
$subC = '33333333-3333-3333-3333-333333333333'
$law = '/subscriptions/99999999-9999-9999-9999-999999999999/resourcegroups/rg-hub/providers/microsoft.operationalinsights/workspaces/log-source'
$oldDcrs = @(
    '/subscriptions/43fc6c39-e53d-449d-9871-6d66f95ed2f3/resourceGroups/rg-hub-sand-resource-01/providers/Microsoft.Insights/dataCollectionRules/dcr-hub-sand-vmInsights-01'
    '/subscriptions/43fc6c39-e53d-449d-9871-6d66f95ed2f3/resourceGroups/rg-hub-sand-resource-01/providers/Microsoft.Insights/dataCollectionRules/logrule-hub-sand-vm-01'
)

function Assert-LockTest {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "$script:scenario / $Message"
    }
}

# 試験用の作業フォルダを作る。common.ps1の写しのparamの直後に、Azure CLIとAzureへの通信を置き換える関数を入れる。
# ロックの作成・削除は応答ファイルへ書き戻し、Azureと同じく後の要求に反映する。
$root = Join-Path $scratch 'repo'
$null = New-Item (Join-Path $root 'migration'), (Join-Path $root 'tools/locks') -ItemType Directory
Copy-Item (Join-Path $Repository 'tools/locks/migration_locks.ps1') (Join-Path $root 'tools/locks')
$common = (Get-Content (Join-Path $Repository 'migration/common.ps1') -Raw) -replace "(?m)^\`$targetWorkspaceId = '[^']*'", "`$targetWorkspaceId = '$law'"
$mocks = @'

# 試験用：Azure CLIとAzureへの通信を、ファイルに置いた応答へ置き換える。
function az {
    $fixture = Get-Content $env:LOCK_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $global:LASTEXITCODE = 0
    $arguments = @($args)
    if (($arguments[0..2] -join ' ') -eq 'account list --all') {
        return (ConvertTo-Json @($fixture.Accounts) -Compress)
    }
    if (($arguments[0..1] -join ' ') -eq 'account get-access-token') {
        return (ConvertTo-Json @{ accessToken = $fixture.Token; expires_on = '4102444800' } -Compress)
    }
    throw "想定外のaz: $arguments"
}
function Start-Sleep { }
function Invoke-WebRequest {
    param($Uri, $Method = 'Get', $Headers, $ContentType, $TimeoutSec, $Body, [switch]$SkipHttpErrorCheck, $OperationTimeoutSeconds)
    $fixture = Get-Content $env:LOCK_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $path = [Uri]::UnescapeDataString(([uri]$Uri).AbsolutePath)
    $line = "$Method $path"
    if ($Method -eq 'Delete' -and $path -match '^/subscriptions/([^/]+)/' -and -not (Test-Path (Join-Path $env:LOCK_RECORD_DIRECTORY "$($Matches[1]).json"))) {
        $line += ' BEFORE-RECORD'
    }
    Set-Content (Join-Path $env:LOCK_REQUESTS ([DateTime]::UtcNow.Ticks.ToString() + [guid]::NewGuid().ToString('N'))) $line
    $response = @{ StatusCode = 200; Headers = @{}; Content = '{"value":[]}' }
    $notFound = { $response.StatusCode = 404; $response.Content = '{"error":{"code":"ResourceNotFound"}}' }
    if ($path -match '^/subscriptions/([^/]+)$') {
        $response.Content = ConvertTo-Json @{ state = $fixture.States[$Matches[1]] ?? 'Enabled' } -Compress
    }
    elseif ($path -match '^/subscriptions/([^/]+)/resources$') {
        $resources = @($fixture.Resources | Where-Object { $_.id -like "/subscriptions/$($Matches[1])/*" })
        if ($Uri -match 'resourceType') {
            $type = [regex]::Match([Uri]::UnescapeDataString($Uri), "resourceType eq '([^']+)'").Groups[1].Value
            $resources = @($resources | Where-Object type -eq $type)
        }
        $response.Content = ConvertTo-Json @{ value = $resources } -Depth 10 -Compress
    }
    elseif ($path -match '^(.+)/providers/Microsoft\.Insights/diagnosticSettings$') {
        $response.Content = ConvertTo-Json @{ value = @($fixture.Settings[$Matches[1]]) } -Depth 10 -Compress
    }
    elseif ($path -match '/associations$') {
        $response.Content = '{"value":[]}'
    }
    elseif ($path -match '^/subscriptions/([^/]+)/providers/Microsoft\.Authorization/locks$') {
        $sub = $Matches[1]
        $response.Content = ConvertTo-Json @{ value = @($fixture.Locks.Values | Where-Object { $_.id -like "/subscriptions/$sub/*" }) } -Depth 10 -Compress
    }
    elseif ($path -match '/providers/Microsoft\.Authorization/locks/[^/]+$') {
        $key = @($fixture.Locks.Keys | Where-Object { $_ -eq $path })[0]
        # 読み直しの遅れの試験：外した・作った直後のGETに、Lagの回数だけ前の内容を返す。
        $stale = $fixture.Stale[$path]
        if ($Method -eq 'Get' -and $stale -and $stale.Count -gt 0) {
            $stale.Count--
            if ($stale.Lock) { $response.Content = ConvertTo-Json $stale.Lock -Depth 10 -Compress } else { & $notFound }
        }
        elseif ($Method -eq 'Get') {
            if ($key) { $response.Content = ConvertTo-Json $fixture.Locks[$key] -Depth 10 -Compress } else { & $notFound }
        }
        elseif ($Method -eq 'Delete') {
            if ($key -and $fixture.Lag) { $fixture.Stale[$path] = @{ Lock = $fixture.Locks[$key]; Count = $fixture.Lag } }
            if ($key) { $fixture.Locks.Remove($key) }
            $response.Content = ''
        }
        elseif ($Method -eq 'Put') {
            $scope = $path -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''
            if ($scope -in $fixture.MissingScopes) {
                $response.StatusCode = 404
                $response.Content = '{"error":{"code":"ParentResourceNotFound"}}'
            }
            else {
                $sent = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -AsHashtable
                if ($fixture.Lag) { $fixture.Stale[$path] = @{ Lock = $(if ($key) { $fixture.Locks[$key] }); Count = $fixture.Lag } }
                $fixture.Locks[$path] = @{ id = $path; name = $path.Split('/')[-1]; type = 'Microsoft.Authorization/locks'; properties = $sent.properties }
                $response.Content = ConvertTo-Json $fixture.Locks[$path] -Depth 10 -Compress
            }
        }
        [IO.File]::WriteAllText($env:LOCK_FIXTURE, (ConvertTo-Json $fixture -Depth 14), [Text.UTF8Encoding]::new($false))
        # 途中停止の試験：指定した種類の最初の書き込みをAzureへ反映した直後に、プロセスを終了する。
        if ($env:LOCK_KILL -and $env:LOCK_KILL -eq $Method) {
            [Environment]::Exit(9)
        }
    }
    elseif ($path -match '^/subscriptions/[^/]+/resourceGroups/[^/]+$') {
        if ($path -in $fixture.Groups) { $response.Content = ConvertTo-Json @{ id = $path; location = 'japaneast' } -Compress } else { & $notFound }
    }
    else {
        throw "想定外のURL: $Method $Uri"
    }
    [pscustomobject]$response
}
'@
$common = $common.Replace('param([switch]$SkipCsv)', "param([switch]`$SkipCsv)`n$mocks")
[IO.File]::WriteAllText((Join-Path $root 'migration/common.ps1'), $common, [Text.UTF8Encoding]::new($true))
$destination = 'rg-lm-dev-monitor-01'
@(
    'SubscriptionName,ResourceGroup,StorageAccount,WorkspaceName,LogDestination,VmLogDestination'
    "$subA,$destination,stlmdevjpe01,log-lm-dev-archive-01,Log,Log"
    "$subB,$destination,,log-lm-dev-archive-01,Log,Log"
    "$subC,$destination,,log-lm-dev-archive-01,Log,Log"
) | Set-Content (Join-Path $root 'migration/targets.csv') -Encoding utf8BOM
$tool = Join-Path $root 'tools/locks/migration_locks.ps1'
$output = Join-Path $scratch 'generated'
$lockRecord = Join-Path $root "migration/records/dev/locks/$subA.json"
$env:LOCK_FIXTURE = Join-Path $scratch 'fixture.json'
$env:LOCK_REQUESTS = Join-Path $scratch 'requests'
$env:LOCK_RECORD_DIRECTORY = Split-Path $lockRecord -Parent

function New-Token {
    param([string[]]$Amr)
    'h.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json @{ oid = 'me'; idtyp = 'user'; amr = $Amr } -Compress))).TrimEnd('=').Replace('+', '-').Replace('/', '_') + '.s'
}
$app = "/subscriptions/$subA/resourceGroups/rg-app"
$id = @{
    nsg1 = "$app/providers/Microsoft.Network/networkSecurityGroups/nsg1"
    nsg2 = "$app/providers/Microsoft.Network/networkSecurityGroups/nsg2"
    nsg3 = "$app/providers/Microsoft.Network/networkSecurityGroups/nsg3"
    nsgB = "/subscriptions/$subB/resourceGroups/rg-b/providers/Microsoft.Network/networkSecurityGroups/nsgB"
}
$lockPath = '/providers/Microsoft.Authorization/locks'
$lock = @{
    Group = "$app$lockPath/lock-rg"
    Nsg1 = "$($id.nsg1)$lockPath/lock-nsg1"
    Nsg2 = "$($id.nsg2)$lockPath/lock-nsg2"
    Nsg3 = "$($id.nsg3)$lockPath/lock-nsg3"
    Note = "$app$lockPath/lock-note"
    Destination = "/subscriptions/$subA/resourceGroups/$destination$lockPath/lock-destination"
    Storage = "/subscriptions/$subA/resourceGroups/$destination/providers/Microsoft.Storage/storageAccounts/stlmdevjpw01$lockPath/lock-storage"
    OtherStorage = "/subscriptions/$subA/resourceGroups/$destination/providers/Microsoft.Storage/storageAccounts/stotherjpe01$lockPath/lock-other"
    Dcr = "/subscriptions/$subA/resourceGroups/$destination/providers/Microsoft.Insights/dataCollectionRules/dcr-lm-dev-archive-01$lockPath/lock-dcr"
    Subscription = "/subscriptions/$subA$lockPath/lock-sub"
    ReadOnly = "/subscriptions/$subB/resourceGroups/rg-b$lockPath/lock-readonly"
    ReadOnlySubscription = "/subscriptions/$subB$lockPath/lock-sub-readonly"
    Unknown = "$($id.nsgB)$lockPath/lock-unknown"
}
function New-Lock {
    param([string]$Id, [string]$Level = 'CanNotDelete', [hashtable]$Extra = @{})
    $properties = @{ level = $Level } + $Extra
    @{ id = $Id; name = $Id.Split('/')[-1]; type = 'Microsoft.Authorization/locks'; properties = $properties }
}
$old = @{ name = 'old'; properties = @{ workspaceId = $law; logs = @(@{ categoryGroup = 'allLogs'; enabled = $true }) } }
$fixture = @{
    Token = New-Token @('pwd', 'mfa')
    States = @{ $subC = 'Disabled' }
    Accounts = @(@{ id = $subA; name = 'sub-a' }, @{ id = $subB; name = 'sub-b' }, @{ id = $subC; name = 'sub-c' })
    Groups = @($app, "/subscriptions/$subA/resourceGroups/$destination")
    Resources = @(
        @{ id = $id.nsg1; type = 'Microsoft.Network/networkSecurityGroups' }
        @{ id = $id.nsg2; type = 'Microsoft.Network/networkSecurityGroups' }
        @{ id = $id.nsg3; type = 'Microsoft.Network/networkSecurityGroups' }
        @{ id = $id.nsgB; type = 'Microsoft.Network/networkSecurityGroups' }
    )
    Settings = @{ $id.nsg1 = @($old); $id.nsgB = @($old) }
    # nsg2と保存先の別のストレージは移行の対象ではなく、lock-noteは種類がNotSpecifiedのため外さない。nsg3の旧設定はstep3で削除済みで、作業記録にだけある。
    # 保存先のリソースグループでは、西日本の名前に変わるストレージと新DCRに直接付いたロックも外す。
    Locks = @{
        $lock.Group = New-Lock $lock.Group -Extra @{ notes = 'RGのロック' }
        $lock.Nsg1 = New-Lock $lock.Nsg1 -Extra @{ owners = @(@{ applicationId = 'app-1' }) }
        $lock.Nsg2 = New-Lock $lock.Nsg2
        $lock.Nsg3 = New-Lock $lock.Nsg3
        $lock.Note = New-Lock $lock.Note 'NotSpecified'
        $lock.Destination = New-Lock $lock.Destination -Extra @{ notes = '保存先' }
        $lock.Subscription = New-Lock $lock.Subscription
        $lock.Storage = New-Lock $lock.Storage
        $lock.OtherStorage = New-Lock $lock.OtherStorage
        $lock.Dcr = New-Lock $lock.Dcr
        $lock.ReadOnly = New-Lock $lock.ReadOnly 'ReadOnly'
        $lock.ReadOnlySubscription = New-Lock $lock.ReadOnlySubscription 'ReadOnly'
    }
    MissingScopes = @()
    Lag = 0
    Stale = @{}
}
function Save-Fixture {
    [IO.File]::WriteAllText($env:LOCK_FIXTURE, (ConvertTo-Json $script:fixture -Depth 14), [Text.UTF8Encoding]::new($false))
    Remove-Item $env:LOCK_REQUESTS -Recurse -Force -ErrorAction SilentlyContinue
    $null = New-Item $env:LOCK_REQUESTS -ItemType Directory
}
function Read-Fixture {
    $script:fixture = Get-Content $env:LOCK_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
}
function Get-Requests {
    @(Get-ChildItem $env:LOCK_REQUESTS -File | Sort-Object Name | ForEach-Object { Get-Content $_.FullName })
}
function Invoke-Tool {
    param([string]$Action, [string]$Log, [string[]]$SubscriptionIds)
    $failed = $false
    $csv = Join-Path $output "locks_$($Action.ToLowerInvariant())_dev.csv"
    Remove-Item $csv -ErrorAction SilentlyContinue
    $selection = @{}
    if ($PSBoundParameters.ContainsKey('SubscriptionIds')) {
        $selection.SubscriptionIds = $SubscriptionIds
    }
    $script:errorMessage = ''
    try { & $tool -Action $Action -OutputDirectory $output @selection *> (Join-Path $scratch $Log) }
    catch { $failed = $true; $script:errorMessage = $_.Exception.Message }
    $script:log = Get-Content (Join-Path $scratch $Log) -Raw
    $script:rows = @(if (Test-Path $csv) { Import-Csv $csv })
    return $failed
}

# step3まで進んだ作業記録。nsg3の旧設定は削除済みのため、Azureの旧設定ではなく、この記録から対象にする。
$recordDirectory = Join-Path $root 'migration/records/dev'
$null = New-Item $recordDirectory -ItemType Directory -Force
$targetA = [ordered]@{
    SubscriptionName = $subA; ResourceGroup = $destination; StorageAccount = 'stlmdevjpe01'; WorkspaceName = 'log-lm-dev-archive-01'; LogDestination = 'Log'; VmLogDestination = 'Log'
    SubscriptionId = $subA; WorkspaceId = "/subscriptions/$subA/resourceGroups/$destination/providers/Microsoft.OperationalInsights/workspaces/log-lm-dev-archive-01"
}
$migrationRecord = @{
    Context = @{ Environment = 'dev'; SourceWorkspace = $law; OldDcrIds = $oldDcrs; DiagnosticName = 'setByAzurePlatformTeam' }
    Target = $targetA
    Destinations = @()
    NewSettings = @()
    OldSettings = @(@{ Id = "$($id.nsg3)/providers/Microsoft.Insights/diagnosticSettings/old"; Kind = 'Diagnostic'; Body = @{ properties = $old.properties } })
}
[IO.File]::WriteAllText((Join-Path $recordDirectory "$subA.json"), (ConvertTo-Json $migrationRecord -Depth 20), [Text.UTF8Encoding]::new($false))

try {
    # ---
    # 外す：記録してから、対象とその親の削除ロック・読み取り専用ロックだけを外す。無効なサブスクリプションは1件も外さない。
    # ---
    Save-Fixture
    $failed = Invoke-Tool 'Remove' 'remove.log'
    Read-Fixture
    $removed = @($rows | Where-Object { $_.SubscriptionId -eq $subA -and $_.Result -eq 'OK' } | ForEach-Object { $_.LockId.Split('/')[-1] } | Sort-Object)
    Assert-LockTest ($failed) 'NGがあるのに止めていません。'
    Assert-LockTest (($removed -join ',') -eq 'lock-dcr,lock-destination,lock-nsg1,lock-nsg3,lock-rg,lock-storage,lock-sub') "外したロックが違います: $($removed -join ',')"
    Assert-LockTest ($fixture.Locks.ContainsKey($lock.Nsg2) -and $fixture.Locks.ContainsKey($lock.Note) -and $fixture.Locks.ContainsKey($lock.OtherStorage) -and -not $fixture.Locks.ContainsKey($lock.Group)) '対象外のロックを外したか、対象のロックが残っています。'
    Assert-LockTest (@($rows | Where-Object { $_.LockId -like '*lock-sub' }).Detail -match 'サブスクリプション全体') 'サブスクリプション全体のロックを警告していません。'
    $rowsB = @($rows | Where-Object SubscriptionId -eq $subB)
    Assert-LockTest (-not $fixture.Locks.ContainsKey($lock.ReadOnly) -and -not $fixture.Locks.ContainsKey($lock.ReadOnlySubscription) -and $rowsB.Count -eq 2 -and @($rowsB | Where-Object Result -eq 'OK').Count -eq 2) '読み取り専用ロックを外していません。'
    Assert-LockTest (@($rowsB | Where-Object { $_.LockId -eq $lock.ReadOnlySubscription }).Detail -match '変更・削除できる') 'サブスクリプション全体の読み取り専用ロックで、変更もできることを警告していません。'
    Assert-LockTest (@($rows | Where-Object SubscriptionId -eq $subC).Detail -match '有効ではありません') '無効なサブスクリプションを止めていません。'
    $requests = Get-Requests
    Assert-LockTest (@($requests | Where-Object { $_ -match 'BEFORE-RECORD' }).Count -eq 0) '記録を書く前にロックを外しています。'
    Assert-LockTest (@($requests | Where-Object { $_ -match "^(Delete|Put) /subscriptions/$subC" }).Count -eq 0 -and @($requests | Where-Object { $_ -match "^Get /subscriptions/$subC/" }).Count -eq 0) '止めたサブスクリプションへ書き込んだか、無効なサブスクリプションを調べています。'
    $savedB = Get-Content (Join-Path $recordDirectory "locks/$subB.json") -Raw | ConvertFrom-Json -AsHashtable
    Assert-LockTest ($savedB.Locks.Count -eq 2 -and @($savedB.Locks.Body.properties.level | Sort-Object -Unique) -join ',' -eq 'ReadOnly') '読み取り専用ロックの種類を記録していません。'
    Assert-LockTest (-not (Test-Path (Join-Path $recordDirectory "locks/$subC.json"))) '外していないサブスクリプションの記録を作っています。'
    $saved = Get-Content $lockRecord -Raw | ConvertFrom-Json -AsHashtable
    Assert-LockTest ($saved.Locks.Count -eq 7 -and @($saved.Locks | Where-Object Id -eq $lock.Nsg1).Body.properties.owners[0].applicationId -eq 'app-1' -and @($saved.Locks | Where-Object Id -eq $lock.Group).Body.properties.notes -eq 'RGのロック') 'ロックの定義を記録していません。'

    # ---
    # もう一度外す：作業中に別の値で付け直されたロックは外し、最初に記録した定義を残す。
    # ---
    $scenario = 'もう一度外す'
    $fixture.Locks[$lock.Nsg1] = New-Lock $lock.Nsg1 -Extra @{ notes = '付け直し' }
    Save-Fixture
    $null = Invoke-Tool 'Remove' 'remove2.log'
    Read-Fixture
    Assert-LockTest (-not $fixture.Locks.ContainsKey($lock.Nsg1) -and @($rows | Where-Object { $_.LockId -eq $lock.Nsg1 }).Detail -match '最初に記録した値') '付け直されたロックを外していないか、知らせていません。'
    $saved = Get-Content $lockRecord -Raw | ConvertFrom-Json -AsHashtable
    $nsg1 = @($saved.Locks | Where-Object Id -eq $lock.Nsg1)[0]
    Assert-LockTest ($saved.Locks.Count -eq 7 -and $nsg1.Body.properties.owners[0].applicationId -eq 'app-1' -and -not $nsg1.Body.properties.notes) '最初に記録した定義を上書きしています。'

    # ---
    # 確認：記録が残っていれば、外したままとしてNGにする。Azureへは読み取りだけ。
    # ---
    $scenario = '確認（外したまま）'
    Save-Fixture
    $failed = Invoke-Tool 'Check' 'check.log'
    Assert-LockTest ($failed -and @($rows | Where-Object { $_.Result -eq 'NG' -and $_.Detail -match '外したまま' }).Count -eq 9) '外したままのロックを見つけていません。'
    Assert-LockTest (@(Get-Requests | Where-Object { $_ -notmatch '^Get ' }).Count -eq 0) '確認で書き込んでいます。'

    # ---
    # 戻す：記録の定義で作って読み直す。場所が削除されたロックは飛ばし、別の値で付けられたロックは上書きしない。
    # ---
    $scenario = '戻す（一部NG）'
    $fixture.Resources = @($fixture.Resources | Where-Object id -ne $id.nsg3)
    $fixture.MissingScopes = @($id.nsg3)
    $fixture.Locks[$lock.Destination] = New-Lock $lock.Destination -Extra @{ notes = '担当者が付けた' }
    Save-Fixture
    $failed = Invoke-Tool 'Restore' 'restore.log'
    Read-Fixture
    $byName = @{}
    foreach ($row in $rows) { $byName[$row.LockId.Split('/')[-1]] = $row }
    Assert-LockTest ($failed -and $byName['lock-destination'].Result -eq 'NG' -and $fixture.Locks[$lock.Destination].properties.notes -eq '担当者が付けた') '別の値のロックを上書きしたか、NGにしていません。'
    Assert-LockTest ($byName['lock-nsg3'].Result -eq 'SKIP' -and -not $fixture.Locks.ContainsKey($lock.Nsg3)) '削除されたリソースのロックを飛ばしていません。'
    Assert-LockTest ($byName['lock-rg'].Result -eq 'OK' -and $fixture.Locks[$lock.Group].properties.notes -eq 'RGのロック' -and $fixture.Locks[$lock.Nsg1].properties.owners[0].applicationId -eq 'app-1' -and -not $fixture.Locks[$lock.Nsg1].properties.notes) '記録した定義で戻していません。'
    Assert-LockTest (@(Get-Requests | Where-Object { $_ -match "^Put .*lock-destination" }).Count -eq 0) '別の値のロックへ書き込んでいます。'
    Assert-LockTest ($fixture.Locks[$lock.ReadOnly].properties.level -eq 'ReadOnly' -and $fixture.Locks[$lock.ReadOnlySubscription].properties.level -eq 'ReadOnly' -and -not (Test-Path (Join-Path $recordDirectory "locks/$subB.json"))) '読み取り専用ロックを戻していないか、戻したサブスクリプションの記録を片付けていません。'
    Assert-LockTest (Test-Path $lockRecord) 'NGが残るのに記録を片付けています。'
    Save-Fixture
    $failed = Invoke-Tool 'Check' 'check-partial.log'
    $byName = @{}
    foreach ($row in $rows) { $byName[$row.LockId.Split('/')[-1]] = $row }
    Assert-LockTest ($failed -and $byName['lock-rg'].Detail -match '記録が残っている' -and $byName['lock-destination'].Detail -match '別の値' -and $byName['lock-nsg3'].Detail -match '外したまま') '確認で、戻したロック・別の値のロック・外したままのロックを分けていません。'

    # ---
    # もう一度戻す：NGの原因を直すと、残りを戻し、記録をrestored/へ移す。
    # ---
    $scenario = 'もう一度戻す'
    $fixture.Locks.Remove($lock.Destination)
    Save-Fixture
    $failed = Invoke-Tool 'Restore' 'restore2.log'
    Read-Fixture
    Assert-LockTest (-not $failed -and $fixture.Locks[$lock.Destination].properties.notes -eq '保存先') '残りのロックを戻していません。'
    Assert-LockTest (@($rows | Where-Object { $_.LockId -eq $lock.Group }).Detail -eq '戻し済み' -and @(Get-Requests | Where-Object { $_ -match '^Put .*lock-rg' }).Count -eq 0) '戻し済みのロックを作り直しています。'
    Assert-LockTest (-not (Test-Path $lockRecord) -and @(Get-ChildItem (Join-Path $recordDirectory 'locks/restored') -Filter "$subA-*.json").Count -eq 1) '記録をrestored/へ移していません。'
    Assert-LockTest (@(Get-ChildItem $recordDirectory -Filter '*.json').Name -join ',' -eq "$subA.json") '移行の作業記録のフォルダにロックの記録を置いています。'

    # ---
    # 確認（戻し済み）：記録がなければNGにしない。
    # ---
    $scenario = '確認（戻し済み）'
    Save-Fixture
    $failed = Invoke-Tool 'Check' 'check2.log'
    Assert-LockTest (-not $failed -and $rows.Count -eq 0) '戻し済みなのにNGにしています。'

    # ---
    # MFAがないトークン：書き込む前に止め、記録も作らない。
    # ---
    $scenario = 'MFAなし'
    $fixture.Token = New-Token @('pwd')
    Save-Fixture
    $failed = Invoke-Tool 'Remove' 'mfa.log'
    Assert-LockTest ($failed -and @($rows | Where-Object SubscriptionId -eq $subA).Detail -match 'MFA') 'MFAがないのに止めていません。'
    Assert-LockTest (@(Get-Requests | Where-Object { $_ -match '^(Delete|Put) ' }).Count -eq 0 -and -not (Test-Path $lockRecord)) 'MFAがないのに書き込んだか、記録を作っています。'
    $fixture.Token = New-Token @('pwd', 'mfa')

    # ---
    # Sub IDの指定：指定したサブスクリプションだけを扱う。CSVにないIDや重複は、Azureへ問い合わせる前に止める。
    # ---
    $scenario = 'Sub IDの指定'
    Save-Fixture
    $failed = Invoke-Tool 'Remove' 'filter.log' -SubscriptionIds @($subC)
    Assert-LockTest ($failed -and @($rows.SubscriptionId | Sort-Object -Unique) -join ',' -eq $subC -and @(Get-Requests | Where-Object { $_ -match "/subscriptions/($subA|$subB)" }).Count -eq 0) '指定していないサブスクリプションを扱っています。'
    foreach ($selection in @(, @('44444444-4444-4444-4444-444444444444')), @(, @($subA, $subA))) {
        Save-Fixture
        $failed = Invoke-Tool 'Remove' 'filter2.log' -SubscriptionIds $selection[0]
        Assert-LockTest ($failed -and $errorMessage -match '重複なく' -and @(Get-Requests).Count -eq 0) "誤ったSub IDの指定で止めていません: $($selection[0] -join ',')"
    }

    # ---
    # 種類を確認できないロック：そのサブスクリプションのロックは1件も外さず、記録も作らない。
    # ---
    $scenario = '種類を確認できないロック'
    $fixture.Locks[$lock.Unknown] = New-Lock $lock.Unknown 'Unknown'
    Save-Fixture
    $failed = Invoke-Tool 'Remove' 'unknown.log' -SubscriptionIds @($subB)
    Read-Fixture
    Assert-LockTest ($failed -and @($rows | Where-Object SubscriptionId -eq $subB).Detail -match '種類を確認できない' -and $fixture.Locks.ContainsKey($lock.ReadOnly)) '種類を確認できないロックで止めていません。'
    Assert-LockTest (@(Get-Requests | Where-Object { $_ -match '^(Delete|Put) ' }).Count -eq 0 -and -not (Test-Path (Join-Path $recordDirectory "locks/$subB.json"))) '種類を確認できないロックがあるのに書き込んだか、記録を作っています。'
    $fixture.Locks.Remove($lock.Unknown)

    # ---
    # 読み直しの遅れ：外した・作った直後に前の内容が返っても、待って読み直し、NGにしない。
    # ---
    $scenario = '読み直しの遅れ'
    $fixture.Lag = 2
    Save-Fixture
    $failed = Invoke-Tool 'Remove' 'lag-remove.log' -SubscriptionIds @($subB)
    Read-Fixture
    Assert-LockTest (-not $failed -and -not $fixture.Locks.ContainsKey($lock.ReadOnly) -and @(Get-Requests | Where-Object { $_ -eq "Get $($lock.ReadOnly)" }).Count -eq 3) '外した直後の古い内容でNGにしたか、読み直していません。'
    Save-Fixture
    $failed = Invoke-Tool 'Restore' 'lag-restore.log' -SubscriptionIds @($subB)
    Read-Fixture
    Assert-LockTest (-not $failed -and $fixture.Locks[$lock.ReadOnly].properties.level -eq 'ReadOnly' -and @(Get-Requests | Where-Object { $_ -eq "Get $($lock.ReadOnly)" }).Count -eq 4) '作った直後の古い内容でNGにしたか、読み直していません。'
    $fixture.Lag = 0

    # ---
    # 途中で止まった場合：外す・戻すの途中でプロセスが終了しても、もう一度実行すれば残りを続け、記録した値で戻す。
    # ---
    $scenario = '途中停止からの再実行'
    Save-Fixture
    $before = @($fixture.Locks.Keys).Count
    $env:LOCK_KILL = 'Delete'
    & pwsh -NoProfile -File $tool -Action Remove -OutputDirectory $output -SubscriptionIds $subA *> (Join-Path $scratch 'kill-remove.log')
    $exitCode = $LASTEXITCODE
    Remove-Item Env:LOCK_KILL
    Read-Fixture
    $saved = Get-Content $lockRecord -Raw | ConvertFrom-Json -AsHashtable
    Assert-LockTest ($exitCode -eq 9 -and @(Get-Requests | Where-Object { $_ -match '^Delete ' }).Count -eq 1 -and @($fixture.Locks.Keys).Count -eq $before - 1 -and $saved.Locks.Count -eq 6) "外す途中で止まった状態を作れていません: exit=$exitCode"
    Save-Fixture
    $failed = Invoke-Tool 'Remove' 'resume-remove.log' -SubscriptionIds @($subA)
    Read-Fixture
    $saved = Get-Content $lockRecord -Raw | ConvertFrom-Json -AsHashtable
    Assert-LockTest (-not $failed -and @($rows | Where-Object Result -eq 'OK').Count -eq 5 -and @($fixture.Locks.Keys).Count -eq $before - 6 -and $saved.Locks.Count -eq 6 -and @($saved.Locks | Where-Object Id -eq $lock.Group).Body.properties.notes -eq 'RGのロック') '再実行で残りのロックを外していないか、記録を変えています。'
    Save-Fixture
    $env:LOCK_KILL = 'Put'
    & pwsh -NoProfile -File $tool -Action Restore -OutputDirectory $output -SubscriptionIds $subA *> (Join-Path $scratch 'kill-restore.log')
    $exitCode = $LASTEXITCODE
    Remove-Item Env:LOCK_KILL
    Read-Fixture
    Assert-LockTest ($exitCode -eq 9 -and @(Get-Requests | Where-Object { $_ -match '^Put ' }).Count -eq 1 -and (Test-Path $lockRecord)) "戻す途中で止まった状態を作れていません: exit=$exitCode"
    Save-Fixture
    $failed = Invoke-Tool 'Restore' 'resume-restore.log' -SubscriptionIds @($subA)
    Read-Fixture
    $restoredLocks = @($saved.Locks | Where-Object { $fixture.Locks.ContainsKey($_.Id) -and $fixture.Locks[$_.Id].properties.level -eq $_.Body.properties.level -and $fixture.Locks[$_.Id].properties.notes -eq $_.Body.properties.notes })
    Assert-LockTest (-not $failed -and $restoredLocks.Count -eq 6 -and @($rows | Where-Object Detail -eq '戻し済み').Count -eq 1 -and @(Get-Requests | Where-Object { $_ -match '^Put ' }).Count -eq 5) '再実行で残りを戻していないか、戻したロックを作り直しています。'
    Assert-LockTest (-not (Test-Path $lockRecord) -and @(Get-ChildItem (Join-Path $recordDirectory 'locks/restored') -Filter "$subA-*.json").Count -eq 2) '記録をrestored/へ移していません。'
    Save-Fixture
    $failed = Invoke-Tool 'Check' 'resume-check.log'
    Assert-LockTest (-not $failed -and $rows.Count -eq 0) '戻した後の確認でNGにしています。'

    # ---
    # 別の環境の記録：そのサブスクリプションは戻さない。
    # ---
    $scenario = '別の環境の記録'
    [IO.File]::WriteAllText($lockRecord, (ConvertTo-Json @{ Context = @{ Environment = 'prod'; SubscriptionId = $subA }; Locks = @(@{ Id = $lock.Nsg2; Body = @{ properties = @{ level = 'CanNotDelete' } } }) } -Depth 10), [Text.UTF8Encoding]::new($false))
    Save-Fixture
    $failed = Invoke-Tool 'Restore' 'context.log'
    Assert-LockTest ($failed -and $rows[0].Detail -match '一致しません' -and @(Get-Requests | Where-Object { $_ -match '^(Delete|Put) ' }).Count -eq 0) '別の環境の記録で戻しています。'
    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    Remove-Item $scratch -Recurse -Force
    Remove-Item Env:LOCK_FIXTURE, Env:LOCK_REQUESTS, Env:LOCK_RECORD_DIRECTORY -ErrorAction SilentlyContinue
}
