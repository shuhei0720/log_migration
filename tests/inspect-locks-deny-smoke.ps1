#Requires -Version 7.0
param([string]$Repository = (Split-Path $PSScriptRoot -Parent))
$ErrorActionPreference = 'Stop'
$checks = 0
$scenarioCount = 5
$scenario = 'ロック'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('inspect-locks-' + [guid]::NewGuid().ToString('N'))
$null = New-Item $scratch -ItemType Directory
$subA = '11111111-1111-1111-1111-111111111111'
$subB = '22222222-2222-2222-2222-222222222222'
$executor = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
$law = '/subscriptions/99999999-9999-9999-9999-999999999999/resourcegroups/rg-hub/providers/microsoft.operationalinsights/workspaces/log-source'
$oldDcr = '/subscriptions/43fc6c39-e53d-449d-9871-6d66f95ed2f3/resourceGroups/rg-hub-sand-resource-01/providers/Microsoft.Insights/dataCollectionRules/dcr-hub-sand-vmInsights-01'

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
$null = New-Item (Join-Path $root 'migration'), (Join-Path $root 'tools/locks') -ItemType Directory
Copy-Item (Join-Path $Repository 'tools/locks/inspect_locks_deny.ps1') (Join-Path $root 'tools/locks')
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
        return (ConvertTo-Json @{ accessToken = $fixture.Token; expires_on = '4102444800' } -Compress)
    }
    throw "想定外のaz: $arguments"
}
function Invoke-WebRequest {
    param($Uri, $Method = 'Get', $Headers, $ContentType, $TimeoutSec, $Body, [switch]$SkipHttpErrorCheck, $OperationTimeoutSeconds)
    Set-Content (Join-Path $env:INSPECT_REQUESTS ([guid]::NewGuid().ToString('N'))) "$Method $Uri"
    $fixture = Get-Content $env:INSPECT_FIXTURE -Raw | ConvertFrom-Json -AsHashtable
    $path = [Uri]::UnescapeDataString(([uri]$Uri).AbsolutePath)
    $response = @{ StatusCode = 200; Headers = @{}; Content = '{"value":[]}' }
    $value = $null
    if ($path -match '^/subscriptions/([^/]+)/resources$') {
        $value = $fixture.Resources[$Matches[1]]
    }
    elseif ($path -match '^(.+)/providers/Microsoft\.Insights/diagnosticSettings$') {
        $value = $fixture.Settings[$Matches[1]]
        if ($value -eq 'NotSupported') {
            $response.StatusCode = 400
            $response.Content = '{"error":{"code":"ResourceTypeNotSupported"}}'
        }
        elseif ($value -eq 'Fail') {
            $response.StatusCode = 403
            $response.Content = '{"error":{"code":"AuthorizationFailed"}}'
        }
    }
    elseif ($path -match '/associations$') {
        $value = @($fixture.Associations[$path -replace '/associations$', ''] | ForEach-Object { @{ id = $_ } })
    }
    elseif ($path -match '/dataCollectionRuleAssociations/[^/]+$') {
        $response.Content = ConvertTo-Json @{ id = $path; properties = @{ dataCollectionRuleId = $fixture.OldDcr } } -Compress
    }
    elseif ($path -match '^/subscriptions/([^/]+)/providers/Microsoft\.Authorization/(locks|denyAssignments)$') {
        $pages = $fixture[$Matches[2]][$Matches[1]]
        if ($pages -eq 'Fail') {
            $response.StatusCode = 403
            $response.Content = '{"error":{"code":"AuthorizationFailed"}}'
        }
        elseif ($Uri -match 'page=2') {
            $value = $pages[1]
        }
        elseif ($pages) {
            $response.Content = ConvertTo-Json @{ value = @($pages[0]); nextLink = "https://management.azure.com${path}?api-version=2020-05-01&page=2" } -Depth 12 -Compress
        }
    }
    elseif ($path -match '^(.+)/providers/Microsoft\.Authorization/permissions$') {
        $value = $fixture.Permissions[$Matches[1]]
    }
    elseif ($path -match '^(.+)/providers/Microsoft\.Resources/deployments$') {
        $value = $fixture.Deployments[$Matches[1]]
    }
    elseif ($path -match '/providers/Microsoft\.Authorization/policyAssignments$') {
        $value = $fixture.PolicyAssignments
    }
    elseif ($path -match '/(policyDefinitions|policySetDefinitions)/') {
        $response.Content = ConvertTo-Json $fixture.PolicyDefinitions[$path] -Depth 12 -Compress
    }
    else {
        throw "想定外のURL: $Uri"
    }
    if ($null -ne $value -and $response.StatusCode -eq 200) {
        $response.Content = ConvertTo-Json @{ value = @($value) } -Depth 12 -Compress
    }
    [pscustomobject]$response
}
'@
# CSVの読込みでもAzure CLIを置き換えるよう、関数はparamの直後に入れる。
$common = $common.Replace('param([switch]$SkipCsv)', "param([switch]`$SkipCsv)`n$mocks")
[IO.File]::WriteAllText((Join-Path $root 'migration/common.ps1'), $common, [Text.UTF8Encoding]::new($true))
$destinationGroup = 'rg-lm-dev-monitor-01'
@(
    'SubscriptionName,ResourceGroup,StorageAccount,WorkspaceName,LogDestination,VmLogDestination'
    "sub-a,$destinationGroup,,log-lm-dev-archive-01,Log,Log"
    "$subB,$destinationGroup,,log-lm-dev-archive-01,None,None"
) | Set-Content (Join-Path $root 'migration/targets.csv') -Encoding utf8BOM
$output = Join-Path $scratch 'generated'
$env:INSPECT_FIXTURE = Join-Path $scratch 'fixture.json'
$env:INSPECT_REQUESTS = Join-Path $scratch 'requests'

# 応答を作る。旧設定はnsg1（日本語名）・nsg3・st1の診断設定と、vm1のDCR関連付け。nsg2には旧設定がない。
$subscription = "/subscriptions/$subA"
$app = "$subscription/resourceGroups/rg-app"
$other = "$subscription/resourceGroups/rg-other"
$destination = "$subscription/resourceGroups/$destinationGroup"
$id = @{
    nsg1 = "$app/providers/Microsoft.Network/networkSecurityGroups/nsg1"
    nsg2 = "$app/providers/Microsoft.Network/networkSecurityGroups/nsg2"
    nsg3 = "$other/providers/Microsoft.Network/networkSecurityGroups/nsg3"
    st1 = "$app/providers/Microsoft.Storage/storageAccounts/st1"
    vm1 = "$app/providers/Microsoft.Compute/virtualMachines/vm1"
}
$lockPath = '/providers/Microsoft.Authorization/locks'
$lock = @{
    App = "$app$lockPath/lock-app"
    Nsg1 = "$($id.nsg1)$lockPath/lock-nsg1"
    Nsg3 = "$($id.nsg3)$lockPath/lock-nsg3"
    Backup = "$($id.st1)$lockPath/AzureBackupProtectionLock"
    Subscription = "$subscription$lockPath/lock-sub"
    Destination = "$destination$lockPath/lock-destination"
    Nsg2 = "$($id.nsg2)$lockPath/lock-nsg2"
    Note = "$app$lockPath/lock-note"
}
function New-Lock {
    param([string]$Id, [string]$Level)
    @{ id = $Id; name = $Id.Split('/')[-1]; properties = @{ level = $Level; notes = "メモ $($Id.Split('/')[-1])" } }
}
$old = @{ name = '旧 設定'; properties = @{ workspaceId = $law } }
$token = 'header.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("{`"oid`":`"$executor`",`"idtyp`":`"user`"}")).TrimEnd('=').Replace('+', '-').Replace('/', '_') + '.sign'
$mg = '/providers/Microsoft.Management/managementGroups/mg'
$dine = @{ properties = @{ policyRule = @{ then = @{ effect = 'deployIfNotExists'; details = @{ type = 'Microsoft.Authorization/locks'; deployment = @{ properties = @{} } } } } } }
$audit = @{ properties = @{ policyRule = @{ then = @{ effect = 'auditIfNotExists'; details = @{ type = 'Microsoft.Authorization/locks' } } } } }
$fixture = @{
    Token = $token
    OldDcr = $oldDcr
    Accounts = @(@{ id = $subA; name = 'sub-a' }, @{ id = $subB; name = 'sub-b' })
    Resources = @{
        $subA = @(
            @{ id = $id.nsg1; type = 'Microsoft.Network/networkSecurityGroups' }
            @{ id = $id.nsg2; type = 'Microsoft.Network/networkSecurityGroups' }
            @{ id = $id.nsg3; type = 'Microsoft.Network/networkSecurityGroups' }
            @{ id = $id.st1; type = 'Microsoft.Storage/storageAccounts'; kind = 'FileStorage' }
            @{ id = $id.vm1; type = 'Microsoft.Compute/virtualMachines' }
        )
        $subB = @()
    }
    Settings = @{
        $id.nsg1 = @($old)
        $id.nsg3 = @($old)
        $id.st1 = @($old)
        $id.vm1 = 'NotSupported'
    }
    Associations = @{ $oldDcr = @("$($id.vm1)/providers/Microsoft.Insights/dataCollectionRuleAssociations/assoc1", "/subscriptions/$subB/resourceGroups/x/providers/Microsoft.Compute/virtualMachines/other/providers/Microsoft.Insights/dataCollectionRuleAssociations/assoc1") }
    # ロック。nsg2は旧設定がなく、lock-noteは種類がNotSpecifiedのため、移行に影響しない。2ページ目もある。
    locks = @{
        $subA = @(
            @((New-Lock $lock.App 'CanNotDelete'), (New-Lock $lock.Nsg1 'CanNotDelete'), (New-Lock $lock.Nsg3 'ReadOnly'), (New-Lock $lock.Backup 'CanNotDelete'), (New-Lock $lock.Nsg2 'CanNotDelete'), (New-Lock $lock.Note 'NotSpecified')),
            @((New-Lock $lock.Subscription 'CanNotDelete'), (New-Lock $lock.Destination 'CanNotDelete'))
        )
        $subB = 'Fail'
    }
    # 実行者の権限。nsg3はロックを作れない。サブスクリプションでは、除外する操作でロックを消せない。
    Permissions = @{
        $app = @(@{ actions = @('*'); notActions = @() })
        $id.nsg1 = @(@{ actions = @('*') })
        $id.nsg3 = @(@{ actions = @('*/read', 'Microsoft.Authorization/locks/delete'); notActions = @() })
        $id.st1 = @(@{ actions = @('Microsoft.Authorization/*'); notActions = @() })
        $subscription = @(@{ actions = @('*'); notActions = @('Microsoft.Authorization/*/Delete') })
        $destination = @(@{ actions = @('*'); notActions = @() })
    }
    # lock-appは、リソースグループのデプロイ履歴にある（IDの大文字・小文字が違っても同じロック）。
    Deployments = @{
        $app = @(@{ name = 'deploy-lock'; properties = @{ outputResources = @(@{ id = $lock.App.ToUpperInvariant() }) } }, @{ name = 'deploy-other'; properties = @{ outputResources = @(@{ id = $id.nsg1 }) } })
    }
    # 管理グループの割り当ては、rg-appと保存先を除外する。監査だけのポリシーと、適用しない割り当てはロックを作らない。
    PolicyAssignments = @(
        @{ name = 'mg-lock'; properties = @{ displayName = 'MGのロック作成'; scope = $mg; policyDefinitionId = "$mg/providers/Microsoft.Authorization/policySetDefinitions/set1"; notScopes = @($app, $destination) } }
        @{ name = 'audit-lock'; properties = @{ scope = $subscription; policyDefinitionId = '/providers/Microsoft.Authorization/policyDefinitions/audit-lock' } }
        @{ name = 'not-enforced'; properties = @{ scope = $subscription; enforcementMode = 'DoNotEnforce'; policyDefinitionId = "$mg/providers/Microsoft.Authorization/policyDefinitions/dine-lock" } }
        @{ name = 'rg-other-lock'; properties = @{ scope = $other; policyDefinitionId = "$mg/providers/Microsoft.Authorization/policyDefinitions/dine-lock" } }
    )
    PolicyDefinitions = @{
        "$mg/providers/Microsoft.Authorization/policySetDefinitions/set1" = @{ properties = @{ policyDefinitions = @(@{ policyDefinitionId = '/providers/Microsoft.Authorization/policyDefinitions/audit-lock' }, @{ policyDefinitionId = "$mg/providers/Microsoft.Authorization/policyDefinitions/dine-lock" }) } }
        '/providers/Microsoft.Authorization/policyDefinitions/audit-lock' = $audit
        "$mg/providers/Microsoft.Authorization/policyDefinitions/dine-lock" = $dine
    }
    # 拒否割り当て。
    denyAssignments = @{
        $subA = @(
            @(
                # 全員を対象に、読み取り以外を拒否する（管理対象のリソースグループなど）。
                @{ id = 'deny-app'; properties = @{ denyAssignmentName = 'マネージドRG'; scope = $app; principals = @(@{ id = '00000000-0000-0000-0000-000000000000'; type = 'SystemDefined' }); permissions = @(@{ actions = @('*'); notActions = @('*/read') }); isSystemProtected = $true } }
                # 実行者本人を除外している。
                @{ id = 'deny-excluded'; properties = @{ denyAssignmentName = '除外'; scope = $subscription; principals = @(@{ id = '00000000-0000-0000-0000-000000000000'; type = 'SystemDefined' }); excludePrincipals = @(@{ id = $executor; type = 'User' }); permissions = @(@{ actions = @('*/delete') }) } }
                # 管理グループで、グループを対象に適用除外を拒否する。
                @{ id = 'deny-mg'; properties = @{ denyAssignmentName = 'MG'; scope = $mg; principals = @(@{ id = 'group-1'; type = 'Group' }); permissions = @(@{ actions = @('Microsoft.Authorization/policyExemptions/*') }) } }
                # 子の範囲に適用しない。rg-otherそのものへの操作はない。
                @{ id = 'deny-child'; properties = @{ denyAssignmentName = '子なし'; scope = $other; doNotApplyToChildScopes = $true; principals = @(@{ id = '00000000-0000-0000-0000-000000000000'; type = 'SystemDefined' }); permissions = @(@{ actions = @('*') }) } }
            ),
            @(
                # ほかの利用者だけが対象。
                @{ id = 'deny-user'; properties = @{ denyAssignmentName = '別の利用者'; scope = $destination; principals = @(@{ id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'; type = 'User' }); permissions = @(@{ actions = @('*') }) } }
                # 移行で使わない操作だけを拒否する。
                @{ id = 'deny-network'; properties = @{ denyAssignmentName = 'ネットワーク'; scope = $id.nsg3; principals = @(@{ id = '00000000-0000-0000-0000-000000000000'; type = 'SystemDefined' }); permissions = @(@{ actions = @('Microsoft.Network/*') }) } }
                # 保存先で、ストレージ以外を拒否する。除外にグループがある。
                @{ id = 'deny-destination'; properties = @{ denyAssignmentName = '保存先'; scope = $destination; principals = @(@{ id = '00000000-0000-0000-0000-000000000000'; type = 'SystemDefined' }); excludePrincipals = @(@{ id = 'group-2'; type = 'Group' }); permissions = @(@{ actions = @('*'); notActions = @('Microsoft.Storage/*') }) } }
                # 実行者本人に、ロックの削除だけを拒否する。
                @{ id = 'deny-lock'; properties = @{ denyAssignmentName = 'ロック'; scope = $subscription; principals = @(@{ id = $executor; type = 'User' }); permissions = @(@{ actions = @('Microsoft.Authorization/locks/delete') }) } }
            )
        )
        $subB = 'Fail'
    }
}
function Save-Fixture {
    [IO.File]::WriteAllText($env:INSPECT_FIXTURE, (ConvertTo-Json $script:fixture -Depth 14), [Text.UTF8Encoding]::new($false))
    Remove-Item $env:INSPECT_REQUESTS -Recurse -Force -ErrorAction SilentlyContinue
    $null = New-Item $env:INSPECT_REQUESTS -ItemType Directory
}
function Get-Requests {
    @(Get-ChildItem $env:INSPECT_REQUESTS -File | ForEach-Object { Get-Content $_.FullName })
}

try {
    # ---
    # ロック：旧設定かその親、保存先のリソースグループに付いたロックだけを選び、外せるかと付け直しの手がかりを出す。
    # ---
    Save-Fixture
    $lockPages = $fixture.locks[$subA]
    & (Join-Path $root 'tools/locks/inspect_locks_deny.ps1') -OutputDirectory $output *> (Join-Path $scratch 'run.log')
    $log = Get-Content (Join-Path $scratch 'run.log') -Raw
    $csvPath = Join-Path $output 'locks_dev.csv'
    $rows = @(Import-Csv $csvPath)
    $byName = @{}
    foreach ($row in $rows) { $byName[$row.LockId.Split('/')[-1]] = $row }
    Assert-InspectTest ((@($byName.Keys | Sort-Object) -join ',') -eq 'AzureBackupProtectionLock,lock-app,lock-destination,lock-nsg1,lock-nsg3,lock-sub') "移行に影響するロックの選び方が違います: $(@($byName.Keys) -join ',')"
    Assert-InspectTest ($log -match "${subA}: 移行に影響するロック 6件 / 移行の操作を拒否する割り当て 4件" -and $log -match '移行に影響するロック: 6件') '件数の表示が違います。'
    Assert-InspectTest ($byName['lock-app'].OldSettingCount -eq '3' -and $byName['lock-app'].Blocks -eq 'step3の旧設定の削除・切り戻しの新設定の削除' -and $byName['lock-app'].ScopeType -eq 'リソースグループ') 'リソースグループの削除ロックの影響が違います。nsg1・st1・vm1の旧設定3件です。'
    Assert-InspectTest ($byName['lock-nsg3'].Blocks -eq 'step1・step3・切り戻しのすべての変更' -and $byName['lock-nsg3'].ScopeType -eq 'リソース') '読み取り専用ロックの影響が違います。'
    Assert-InspectTest ($byName['lock-destination'].OldSettingCount -eq '0' -and $byName['lock-destination'].Blocks -eq '切り戻しの新設定の削除') '保存先のロックの影響が違います。'
    Assert-InspectTest ($byName['lock-sub'].ScopeType -eq 'サブスクリプション' -and $byName['lock-sub'].OldSettingCount -eq '4') 'サブスクリプションのロックの影響が違います。'
    Assert-InspectTest ($byName['lock-app'].Example -like "$app/*" -and $byName['lock-nsg1'].Example -ceq "$($id.nsg1)/providers/Microsoft.Insights/diagnosticSettings/旧 設定") '影響する対象の例が、エスケープを戻したIDになっていません。'
    Assert-InspectTest ($byName['lock-app'].CanRemove -eq 'できる' -and $byName['AzureBackupProtectionLock'].CanRemove -eq 'できる' -and $byName['lock-destination'].CanRemove -eq 'できる' -and $byName['lock-nsg1'].CanRemove -eq 'できる') 'ロックを外せる権限の判定が違います。'
    Assert-InspectTest ($byName['lock-nsg3'].CanRemove -eq 'できない（権限なし: Microsoft.Authorization/locks/write）') '付け直せない権限を見落としています。'
    Assert-InspectTest ($byName['lock-sub'].CanRemove -eq 'できない（権限なし: Microsoft.Authorization/locks/delete）') '除外する操作（notActions）を見落としています。'
    Assert-InspectTest ($byName['lock-app'].Recreate -eq 'デプロイ deploy-lock で作成。再デプロイで付け直される可能性がある') "デプロイ履歴の手がかりが違います: $($byName['lock-app'].Recreate)"
    Assert-InspectTest ($byName['AzureBackupProtectionLock'].Recreate -like 'Azure Backup*') "Azure Backupの手がかりが違います: $($byName['AzureBackupProtectionLock'].Recreate)"
    Assert-InspectTest ($byName['lock-nsg3'].Recreate -eq 'ポリシー MGのロック作成 がロックを作る。付け直される可能性がある / ポリシー rg-other-lock がロックを作る。付け直される可能性がある') "リソースグループのポリシーの手がかりが違います: $($byName['lock-nsg3'].Recreate)"
    Assert-InspectTest ($byName['lock-sub'].Recreate -eq 'ポリシー MGのロック作成 がロックを作る。付け直される可能性がある') "管理グループのポリシーの手がかりが違います: $($byName['lock-sub'].Recreate)"
    Assert-InspectTest ($byName['lock-destination'].Recreate -like 'Azureからは判定できない*') '手がかりがないロックの表示が違います。除外した範囲にポリシーを当てています。'
    Assert-InspectTest ($byName['lock-app'].Notes -eq 'メモ lock-app') 'ロックのメモを出していません。'
    Assert-InspectTest ($log -match "${subB}: 調べられませんでした" -and $log -match '調べられなかったサブスクリプションが1件') '調べられなかったサブスクリプションを警告していません。'
    Assert-InspectTest ($log -match 'うち実行者が外せない: 2件' -and $log -match 'うち付け直される可能性がある: 4件') '外せない・付け直されるロックの件数が違います。'
    Assert-InspectTest ((([IO.File]::ReadAllBytes($csvPath))[0..2] -join ',') -eq '239,187,191') 'CSVがUTF-8 BOM付きではありません。'
    $requests = Get-Requests
    Assert-InspectTest (@($requests | Where-Object { $_ -notmatch '^Get ' }).Count -eq 0) 'GET以外の要求があります。'
    Assert-InspectTest (@($requests | Where-Object { $_ -match '/permissions\?' }).Count -eq 6) 'ロックの場所ごとに権限を1回だけ調べていません。'
    Assert-InspectTest (@($requests | Where-Object { $_ -match 'dine-lock\?' }).Count -eq 1 -and @($requests | Where-Object { $_ -match '/policy(Set)?Definitions/' }).Count -eq 3) 'ポリシーの定義を読み直しているか、適用しない割り当ての定義を読んでいます。'
    Assert-InspectTest (@($requests | Where-Object { $_ -match "$subA/resources\?" }).Count -eq 1 -and @($requests | Where-Object { $_ -match "$subA/providers/Microsoft\.Authorization/locks\?" }).Count -eq 2) '旧設定とロック一覧を、ロックと拒否割り当てで別々に読んでいます。'

    # ---
    # 拒否割り当て：移行の操作を、実行者に対して拒否するものだけを選ぶ。
    # ---
    $scenario = '拒否割り当て'
    $csvPath = Join-Path $output 'deny_assignments_dev.csv'
    $rows = @(Import-Csv $csvPath)
    $byId = @{}
    foreach ($row in $rows) { $byId[$row.DenyAssignmentId] = $row }
    Assert-InspectTest ((@($byId.Keys | Sort-Object) -join ',') -eq 'deny-app,deny-destination,deny-lock,deny-mg') "拒否割り当ての選び方が違います: $(@($byId.Keys) -join ',')"
    Assert-InspectTest ($log -match '移行の操作を拒否する割り当て: 4件' -and $log -match 'うち拒否: 2件' -and $log -match 'うち要確認（グループ）: 2件') '件数の表示が違います。'
    $appActions = @($byId['deny-app'].DeniedActions -split ', ' | Sort-Object)
    $expected = @('Microsoft.Authorization/locks/delete', 'Microsoft.Authorization/locks/write', 'Microsoft.Insights/dataCollectionRuleAssociations/delete', 'Microsoft.Insights/dataCollectionRuleAssociations/write', 'Microsoft.Insights/diagnosticSettings/delete', 'Microsoft.Insights/diagnosticSettings/write') | Sort-Object
    Assert-InspectTest ($byId['deny-app'].Result -eq '拒否' -and ($appActions -join ',') -eq ($expected -join ',')) "全員への拒否で、旧設定とロックの操作を出していません: $($byId['deny-app'].DeniedActions)"
    Assert-InspectTest ($byId['deny-app'].Example -like "$app/*" -and $byId['deny-app'].IsSystemProtected -eq 'True') '例か、システムで保護された割り当ての表示が違います。'
    Assert-InspectTest ($byId['deny-mg'].Result -eq '要確認' -and $byId['deny-mg'].DeniedActions -eq 'Microsoft.Authorization/policyExemptions/write, Microsoft.Authorization/policyExemptions/delete') '管理グループの範囲、またはグループの対象者の判定が違います。'
    Assert-InspectTest ($byId['deny-destination'].Result -eq '要確認' -and $byId['deny-destination'].DeniedActions -notmatch 'Microsoft\.Storage' -and $byId['deny-destination'].DeniedActions -match 'resourceGroups/write') '除外するグループ、または除外する操作の判定が違います。'
    Assert-InspectTest ($byId['deny-lock'].Result -eq '拒否' -and $byId['deny-lock'].DeniedActions -eq 'Microsoft.Authorization/locks/delete' -and $byId['deny-lock'].Example -like "*$lockPath/*" -and $byId['deny-lock'].Example -notlike '*lock-destination') '旧設定に効くロックの削除の拒否を見落としています。'
    Assert-InspectTest ((([IO.File]::ReadAllBytes($csvPath))[0..2] -join ',') -eq '239,187,191') 'CSVがUTF-8 BOM付きではありません。'

    # ---
    # 該当なし：ロックと拒否割り当てがなければ、見出しだけのCSVを作る。
    # ---
    $scenario = '該当なし'
    $fixture.locks[$subA] = @(@(), @())
    $fixture.denyAssignments[$subA] = @(@(), @())
    Save-Fixture
    & (Join-Path $root 'tools/locks/inspect_locks_deny.ps1') -OutputDirectory $output *> (Join-Path $scratch 'empty.log')
    Assert-InspectTest ((Get-Content (Join-Path $output 'locks_dev.csv') -TotalCount 1) -ceq '"SubscriptionId","LockId","Level","ScopeType","Blocks","OldSettingCount","Example","CanRemove","Recreate","Notes","Owners"') 'ロックが0件のCSVが見出しだけになっていません。'
    Assert-InspectTest ((Get-Content (Join-Path $output 'deny_assignments_dev.csv') -TotalCount 1) -ceq '"SubscriptionId","Result","DenyAssignmentName","DenyAssignmentId","Scope","DeniedActions","Example","Description","IsSystemProtected"') '拒否割り当てが0件のCSVが見出しだけになっていません。'
    Assert-InspectTest (@(Import-Csv (Join-Path $output 'locks_dev.csv')).Count -eq 0 -and @(Import-Csv (Join-Path $output 'deny_assignments_dev.csv')).Count -eq 0) '0件のCSVに行があります。'

    # ---
    # 旧設定を集められない：そのサブスクリプションを警告し、ロック・拒否割り当てを読まずに次へ進む。
    # ---
    $scenario = '旧設定の取得失敗'
    $fixture.Settings[$id.nsg2] = 'Fail'
    $fixture.locks[$subB] = @(@(), @())
    $fixture.denyAssignments[$subB] = @(@(), @())
    Save-Fixture
    Remove-Item (Join-Path $output 'locks_dev.csv'), (Join-Path $output 'deny_assignments_dev.csv')
    & (Join-Path $root 'tools/locks/inspect_locks_deny.ps1') -OutputDirectory $output *> (Join-Path $scratch 'fail.log')
    $log = Get-Content (Join-Path $scratch 'fail.log') -Raw
    Assert-InspectTest ($log -match "${subA}: 調べられませんでした / 診断設定を調査できません") '旧設定を集められないサブスクリプションを警告していません。'
    Assert-InspectTest ($log -match "${subB}: 移行に影響するロック 0件 / 移行の操作を拒否する割り当て 0件") 'ほかのサブスクリプションを調べ続けていません。'
    Assert-InspectTest (@(Get-Requests | Where-Object { $_ -match "$subA/providers/Microsoft\.Authorization/(locks|denyAssignments)" }).Count -eq 0) '旧設定を集められないのにロック・拒否割り当てを読んでいます。'
    Assert-InspectTest ((Test-Path (Join-Path $output 'locks_dev.csv')) -and (Test-Path (Join-Path $output 'deny_assignments_dev.csv'))) '失敗があってもCSVを書き出していません。'

    # ---
    # 拒否割り当てだけ読めない：そのサブスクリプションは、ロックの結果もCSVに入れずに警告する。
    # ---
    $scenario = '拒否割り当ての取得失敗'
    $fixture.Settings.Remove($id.nsg2)
    $fixture.locks[$subA] = $lockPages
    $fixture.denyAssignments[$subA] = 'Fail'
    Save-Fixture
    & (Join-Path $root 'tools/locks/inspect_locks_deny.ps1') -OutputDirectory $output *> (Join-Path $scratch 'deny-fail.log')
    $log = Get-Content (Join-Path $scratch 'deny-fail.log') -Raw
    Assert-InspectTest ($log -match "${subA}: 調べられませんでした" -and $log -match '調べられなかったサブスクリプションが1件') '拒否割り当てを読めないサブスクリプションを警告していません。'
    Assert-InspectTest ($log -match '移行に影響するロック: 0件' -and @(Import-Csv (Join-Path $output 'locks_dev.csv')).Count -eq 0) '調べ終えていないサブスクリプションのロックを、CSVに入れています。'
    Assert-InspectTest (@(Get-Requests | Where-Object { $_ -notmatch '^Get ' }).Count -eq 0) 'GET以外の要求があります。'
    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    Remove-Item $scratch -Recurse -Force
    Remove-Item Env:INSPECT_FIXTURE, Env:INSPECT_REQUESTS -ErrorAction SilentlyContinue
}
