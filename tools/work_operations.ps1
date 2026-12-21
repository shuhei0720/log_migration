# ロックと拒否割り当てを調べるツールで共通に使う関数。
# migration/common.ps1を読み込んだ後に読み込む。AzureへはGETだけを送る。

function Get-WorkOperation {
    <#
    .SYNOPSIS
    移行の各工程で、Azureへ書き込む・削除する対象と操作を返す。
    .DESCRIPTION
    CSVの1行と、Get-MigrationPlan -OnlyOldSettingsで集めた旧設定から、作業で使う操作の一覧を作る。
    旧診断設定・旧DCR関連付けはstep3で削除し、切り戻しで書き戻す。
    新しい診断設定・DCR関連付け・適用除外はstep1で作り、切り戻しで削除する。
    保存先のリソースグループ・Log Analytics・ストレージ・DCRはstep1で作る。
    ストレージ名は地域の略称へ置き換える前の名前を使う。リソースグループより上の範囲を調べるには十分なため。
    .PARAMETER Target
    CSVの1行。
    .PARAMETER Plan
    Get-MigrationPlan -OnlyOldSettingsの結果。
    .OUTPUTS
    Id（操作先）・Action（操作名）・Step（工程）を持つ辞書。
    #>
    param($Target, $Plan)
    $resourceGroupId = "/subscriptions/$($Target.SubscriptionId)/resourceGroups/$($Target.ResourceGroup)"
    $dcrName = $Target.WorkspaceName -replace '^log', 'dcr'
    $settingTypes = @{ Diagnostic = 'Microsoft.Insights/diagnosticSettings'; Association = 'Microsoft.Insights/dataCollectionRuleAssociations' }
    foreach ($setting in $Plan.OldSettings) {
        @{ Id = $setting.Id; Action = "$($settingTypes[$setting.Kind])/delete"; Step = 'step3' }
        @{ Id = $setting.Id; Action = "$($settingTypes[$setting.Kind])/write"; Step = '切り戻し' }
    }
    # 新しい診断設定は、旧診断設定のあるリソースと、新しいLog Analytics自身に作る。
    $created = @()
    if ($Target.LogDestination -in @('Storage', 'Log')) {
        $parents = @($Plan.OldSettings | Where-Object Kind -eq 'Diagnostic' | ForEach-Object { $_.Id -replace "$([regex]::Escape($diagnosticPath))/[^/]+$", '' })
        foreach ($parent in @($parents + $Target.WorkspaceId | Sort-Object -Unique)) {
            $created += @{ Id = "$parent$diagnosticPath/$newDiagnosticSettingName"; Type = 'Microsoft.Insights/diagnosticSettings' }
        }
    }
    # VMの送信先がLogなら、新しいDCRと関連付けを作る。
    $oldAssociations = @($Plan.OldSettings | Where-Object Kind -eq 'Association')
    if ($oldAssociations.Count -and $Target.VmLogDestination -eq 'Log') {
        @{ Id = "$resourceGroupId/providers/Microsoft.Insights/dataCollectionRules/$dcrName"; Action = 'Microsoft.Insights/dataCollectionRules/write'; Step = 'step1' }
        foreach ($parent in @($oldAssociations.Id | ForEach-Object { $_ -replace "$([regex]::Escape($associationPath))/[^/]+$", '' } | Sort-Object -Unique)) {
            $created += @{ Id = "$parent$associationPath/$dcrName"; Type = 'Microsoft.Insights/dataCollectionRuleAssociations' }
        }
    }
    foreach ($assignment in $policyAssignments) {
        $created += @{ Id = "/subscriptions/$($Target.SubscriptionId)$($assignment.ExemptionPath)"; Type = 'Microsoft.Authorization/policyExemptions' }
    }
    foreach ($item in $created) {
        @{ Id = $item.Id; Action = "$($item.Type)/write"; Step = 'step1' }
        @{ Id = $item.Id; Action = "$($item.Type)/delete"; Step = '切り戻し' }
    }
    # 保存先を作る。
    @{ Id = $resourceGroupId; Action = 'Microsoft.Resources/subscriptions/resourceGroups/write'; Step = 'step1' }
    @{ Id = $Target.WorkspaceId; Action = 'Microsoft.OperationalInsights/workspaces/write'; Step = 'step1' }
    foreach ($table in @('Event', 'Syslog')) {
        @{ Id = "$($Target.WorkspaceId)/tables/$table"; Action = 'Microsoft.OperationalInsights/workspaces/tables/write'; Step = 'step1' }
    }
    if ($Target.StorageAccount) {
        $storageId = "$resourceGroupId/providers/Microsoft.Storage/storageAccounts/$($Target.StorageAccount)"
        @{ Id = $storageId; Action = 'Microsoft.Storage/storageAccounts/write'; Step = 'step1' }
        @{ Id = "$storageId/$($storageSettingPaths.Blob)"; Action = 'Microsoft.Storage/storageAccounts/blobServices/write'; Step = 'step1' }
        @{ Id = "$storageId/$($storageSettingPaths.Lifecycle)"; Action = 'Microsoft.Storage/storageAccounts/managementPolicies/write'; Step = 'step1' }
        @{ Id = "$storageId/$($storageSettingPaths.Defender)"; Action = 'Microsoft.Security/defenderForStorageSettings/write'; Step = 'step1' }
    }
}

function Get-WorkLock {
    <#
    .SYNOPSIS
    作業の操作を止めるロックと、止められる操作を返す。
    .DESCRIPTION
    サブスクリプション内のロックを全ページ取得し、ロックの設定場所とその配下にある操作を探す。
    削除ロック（CanNotDelete）は削除を、読み取り専用ロック（ReadOnly）は書き込みと削除を止める。
    .PARAMETER SubscriptionId
    ロックを調べるサブスクリプションのID。
    .PARAMETER Operations
    Get-WorkOperationの結果。
    .OUTPUTS
    Lock（ロック）・Scope（設定場所）・Operations（止められる操作）を持つ辞書。
    #>
    param([string]$SubscriptionId, $Operations)
    $url = "https://management.azure.com/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/locks?api-version=2020-05-01"
    while ($url) {
        $page = Invoke-ArmRequest -ResourceId $url
        foreach ($lock in $page.value) {
            $scope = [Uri]::UnescapeDataString($lock.id -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', '')
            $blocked = @($Operations | Where-Object {
                ($_.Id -eq $scope -or $_.Id.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase)) -and
                ($lock.properties.level -eq 'ReadOnly' -or $_.Action -like '*/delete')
            })
            if ($blocked.Count) {
                @{ Lock = $lock; Scope = $scope; Operations = $blocked }
            }
        }
        $url = $page.nextLink
    }
}

function Test-DenyAssignment {
    <#
    .SYNOPSIS
    拒否割り当てが、実行者の操作を拒否するか判定する。
    .DESCRIPTION
    割り当ての範囲に操作先が含まれ、拒否する操作に当てはまり、除外する操作に当てはまらないかを調べる。
    子の範囲に適用しない割り当ては、範囲と同じIDだけを対象にする。
    対象者がEveryoneか実行者本人なら拒否とする。グループが対象者で本人か分からなければ要確認とする。
    除外する対象者に実行者本人がいれば拒否しない。除外にグループがあれば要確認とする。
    .PARAMETER DenyAssignment
    拒否割り当て1件。
    .PARAMETER Id
    操作先のID。
    .PARAMETER Action
    操作名。例：Microsoft.Insights/diagnosticSettings/delete
    .PARAMETER ObjectId
    実行者のオブジェクトID。
    .OUTPUTS
    '拒否'・'要確認'。当てはまらなければ何も返さない。
    #>
    param($DenyAssignment, [string]$Id, [string]$Action, [string]$ObjectId)
    $properties = $DenyAssignment.properties
    $scope = ([string]$properties.scope).TrimEnd('/')
    if (-not ($Id -eq $scope -or (-not $properties.doNotApplyToChildScopes -and $Id.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase)))) {
        return
    }
    $denied = @($properties.permissions | Where-Object {
        $permission = $_
        @($permission.actions | Where-Object { $Action -like $_ }).Count -and -not @($permission.notActions | Where-Object { $Action -like $_ }).Count
    })
    if (-not $denied.Count -or $ObjectId -in @($properties.excludePrincipals.id)) {
        return
    }
    $principals = @($properties.principals)
    if ('00000000-0000-0000-0000-000000000000' -in $principals.id -or $ObjectId -in $principals.id) {
        if (@($properties.excludePrincipals | Where-Object type -eq 'Group').Count) {
            return '要確認'
        }
        return '拒否'
    }
    if (@($principals | Where-Object type -eq 'Group').Count) {
        return '要確認'
    }
}
