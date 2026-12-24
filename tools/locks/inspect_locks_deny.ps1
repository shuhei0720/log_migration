#Requires -Version 7.0
param([string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated'))

# ---
# 準備：移行スクリプトのcommon.ps1から、targets.csvの対象一覧（$targets）と、旧設定を集める処理（Get-MigrationPlan）を読み込む。
# AzureへはGETだけを送り、ロック・拒否割り当て・設定は変更しない。
# ---
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../migration/common.ps1')
$lockColumns = @('SubscriptionId', 'LockId', 'Level', 'ScopeType', 'Blocks', 'OldSettingCount', 'Example', 'CanRemove', 'Recreate', 'Notes', 'Owners')
$denyColumns = @('SubscriptionId', 'Result', 'DenyAssignmentName', 'DenyAssignmentId', 'Scope', 'DeniedActions', 'Example', 'Description', 'IsSystemProtected')
$everyone = '00000000-0000-0000-0000-000000000000'
$lockActions = @('Microsoft.Authorization/locks/delete', 'Microsoft.Authorization/locks/write')
$lockResults = @()
$denyResults = @()
$failedCount = 0
# ポリシーの定義は、同じ管理グループのサブスクリプションで共通のため、一度読んだものは読み直さない。
$policyDefinitions = @{}

foreach ($target in $targets) {
    $subscriptionId = $target.SubscriptionId
    try {
        # ---
        # 1. 移行で変更する対象のIDを集め、サブスクリプションのロックを全ページ読む。
        # 旧設定（step3で削除、切り戻しで復元）は、移行と同じGet-MigrationPlanで集める。新しい診断設定・DCR関連付けも同じリソースに作る。
        # 保存先（Log Analytics・ストレージ・DCR）は保存先のリソースグループに作る。適用除外はサブスクリプションに作るため、親のロックで調べられる。
        # ---
        $plan = Get-MigrationPlan -Target $target -OnlyOldSettings
        $oldIds = @($plan.OldSettings.Id | ForEach-Object { [Uri]::UnescapeDataString($_) })
        $resourceGroupId = "/subscriptions/$subscriptionId/resourceGroups/$($target.ResourceGroup)"
        $targetIds = @($oldIds) + $resourceGroupId + $target.WorkspaceId
        $locks = @()
        $url = "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.Authorization/locks?api-version=2020-05-01"
        while ($url) {
            $page = Invoke-ArmRequest -ResourceId $url
            if ($page.value -isnot [array]) {
                throw "ロック一覧を取得できません: $url"
            }
            $locks += @($page.value)
            $url = $page.nextLink
        }
        # このサブスクリプションの結果は、ロックと拒否割り当ての両方を調べ終えてから、全体の結果へ加える。
        $subscriptionLocks = @()
        $subscriptionDenies = @()

        # ---
        # 2. ロック：対象のIDか、その親（リソース・リソースグループ・サブスクリプション）に付いたロックを選ぶ。
        # 削除ロックはstep3の旧設定の削除と切り戻しの新設定の削除を、読み取り専用ロックはすべての変更を止める。
        # ---
        $lockPolicies = $null
        $permissions = @{}
        $deployments = @{}
        foreach ($lock in $locks) {
            $level = $lock.properties.level
            $lockScope = $lock.id -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''
            $scope = [Uri]::UnescapeDataString($lockScope)
            $covered = @($targetIds | Where-Object { $_ -eq $scope -or $_.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase) })
            if ($level -notin @('CanNotDelete', 'ReadOnly') -or -not $covered.Count) {
                continue
            }
            $oldCount = @($covered | Where-Object { $_ -in $oldIds }).Count
            $blocks = 'step1・step3・切り戻しのすべての変更'
            if ($level -eq 'CanNotDelete') {
                $blocks = '切り戻しの新設定の削除'
                if ($oldCount) {
                    $blocks = 'step3の旧設定の削除・切り戻しの新設定の削除'
                }
            }
            $scopeType = 'リソース'
            if ($scope -match '^/subscriptions/[^/]+$') {
                $scopeType = 'サブスクリプション'
            }
            elseif ($scope -match '^/subscriptions/[^/]+/resourceGroups/[^/]+$') {
                $scopeType = 'リソースグループ'
            }

            # ---
            # 3. ロック：実行者がロックを外して付け直せるか、ロックの場所での実行者の権限から判定する。
            # 拒否割り当ては含まないため、5〜7で調べる。
            # ---
            if (-not $permissions.ContainsKey($lockScope)) {
                $permissions[$lockScope] = @((Invoke-ArmRequest "$lockScope/providers/Microsoft.Authorization/permissions" -ApiVersion '2022-04-01').value)
            }
            $missing = @(foreach ($action in $lockActions) {
                $allowed = @($permissions[$lockScope] | Where-Object {
                    $permission = $_
                    @($permission.actions | Where-Object { $action -like $_ }).Count -and -not @($permission.notActions | Where-Object { $action -like $_ }).Count
                })
                if (-not $allowed.Count) {
                    $action
                }
            })
            $canRemove = 'できる'
            if ($missing.Count) {
                $canRemove = "できない（権限なし: $($missing -join ', ')）"
            }

            # ---
            # 4. ロック：外した後に自動で付け直される手がかりを探す。
            # Azure Backupのロック名、ARM・Bicepのデプロイ履歴、ロックを作るポリシー（deployIfNotExists）の割り当てを調べる。
            # ---
            $hints = @()
            if ($lock.name -eq 'AzureBackupProtectionLock') {
                $hints += 'Azure Backup（ファイル共有のバックアップ）が付けるロック。保護中は付け直される可能性がある'
            }
            $deploymentScope = "/subscriptions/$subscriptionId"
            if ($lockScope -match '^/subscriptions/[^/]+/resourceGroups/[^/]+') {
                $deploymentScope = $Matches[0]
            }
            if (-not $deployments.ContainsKey($deploymentScope)) {
                $deployments[$deploymentScope] = @()
                $url = "https://management.azure.com$deploymentScope/providers/Microsoft.Resources/deployments?api-version=2021-04-01"
                while ($url) {
                    $page = Invoke-ArmRequest -ResourceId $url
                    $deployments[$deploymentScope] += @($page.value)
                    $url = $page.nextLink
                }
            }
            foreach ($deployment in $deployments[$deploymentScope]) {
                if ($lock.id -in @($deployment.properties.outputResources.id)) {
                    $hints += "デプロイ $($deployment.name) で作成。再デプロイで付け直される可能性がある"
                }
            }
            # ロックを作るポリシーの割り当ては、移行に影響するロックが初めて見つかったときに、このサブスクリプションの分を調べる。
            if ($null -eq $lockPolicies) {
                $lockPolicies = @()
                $url = "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.Authorization/policyAssignments?api-version=2022-06-01"
                while ($url) {
                    $page = Invoke-ArmRequest -ResourceId $url
                    foreach ($assignment in $page.value) {
                        if ($assignment.properties.enforcementMode -eq 'DoNotEnforce') {
                            continue
                        }
                        $definitionIds = @($assignment.properties.policyDefinitionId)
                        if ($definitionIds[0] -match '/policySetDefinitions/') {
                            if (-not $policyDefinitions.ContainsKey($definitionIds[0])) {
                                $policyDefinitions[$definitionIds[0]] = Invoke-ArmRequest $definitionIds[0] -ApiVersion '2023-04-01'
                            }
                            $definitionIds = @($policyDefinitions[$definitionIds[0]].properties.policyDefinitions.policyDefinitionId)
                        }
                        foreach ($definitionId in $definitionIds) {
                            if (-not $policyDefinitions.ContainsKey($definitionId)) {
                                $policyDefinitions[$definitionId] = Invoke-ArmRequest $definitionId -ApiVersion '2023-04-01'
                            }
                            $details = $policyDefinitions[$definitionId].properties.policyRule.then.details
                            if ($details.type -eq 'Microsoft.Authorization/locks' -and $details.deployment) {
                                $lockPolicies += $assignment
                                break
                            }
                        }
                    }
                    $url = $page.nextLink
                }
            }
            foreach ($assignment in $lockPolicies) {
                # 管理グループの割り当てはサブスクリプション全体に、サブスクリプション・リソースグループの割り当てはその配下に効く。除外した範囲は除く。
                $assignmentScope = $assignment.properties.scope
                $applies = $assignmentScope -notlike '/subscriptions/*' -or $scope -eq $assignmentScope -or $scope.StartsWith("$assignmentScope/", [StringComparison]::OrdinalIgnoreCase)
                $excluded = @($assignment.properties.notScopes | Where-Object { $_ -and ($scope -eq $_ -or $scope.StartsWith("$_/", [StringComparison]::OrdinalIgnoreCase)) })
                if ($applies -and -not $excluded.Count) {
                    $hints += "ポリシー $($assignment.properties.displayName ?? $assignment.name) がロックを作る。付け直される可能性がある"
                }
            }
            if (-not $hints.Count) {
                $hints += 'Azureからは判定できない。Terraformなどで付けていないか担当者に確認する'
            }

            $subscriptionLocks += [pscustomobject]@{
                SubscriptionId = $subscriptionId
                LockId = $lock.id
                Level = $level
                ScopeType = $scopeType
                Blocks = $blocks
                OldSettingCount = $oldCount
                Example = $covered[0]
                CanRemove = $canRemove
                Recreate = $hints -join ' / '
                Notes = $lock.properties.notes
                Owners = @($lock.properties.owners.applicationId) -join ', '
            }
        }

        # ---
        # 5. 拒否割り当て：移行で変更する対象と操作を集める。
        # 旧設定はstep3で削除し、切り戻しで書き戻す。新しい設定も同じリソースに作り、切り戻しで削除する。
        # 保存先はリソースグループに作り、適用除外はサブスクリプションに作る。
        # 旧設定に効くロックは、step3で外して付け直すため、ロックの削除・作成も加える。
        # ---
        $operations = @(
            foreach ($setting in $plan.OldSettings) {
                $type = 'Microsoft.Insights/dataCollectionRuleAssociations'
                if ($setting.Kind -eq 'Diagnostic') {
                    $type = 'Microsoft.Insights/diagnosticSettings'
                }
                @{ Id = [Uri]::UnescapeDataString($setting.Id); Actions = @("$type/delete", "$type/write") }
            }
            @{ Id = $resourceGroupId; Actions = @(
                'Microsoft.Resources/subscriptions/resourceGroups/write'
                'Microsoft.OperationalInsights/workspaces/write'
                'Microsoft.OperationalInsights/workspaces/tables/write'
                'Microsoft.Storage/storageAccounts/write'
                'Microsoft.Storage/storageAccounts/blobServices/write'
                'Microsoft.Storage/storageAccounts/managementPolicies/write'
                'Microsoft.Security/defenderForStorageSettings/write'
                'Microsoft.Insights/dataCollectionRules/write'
                'Microsoft.Insights/dataCollectionRules/delete'
                'Microsoft.Insights/diagnosticSettings/write'
                'Microsoft.Insights/diagnosticSettings/delete'
            ) }
            foreach ($assignment in $policyAssignments) {
                @{ Id = "/subscriptions/$subscriptionId$($assignment.ExemptionPath)"; Actions = @('Microsoft.Authorization/policyExemptions/write', 'Microsoft.Authorization/policyExemptions/delete') }
            }
        )
        foreach ($lock in $locks) {
            $scope = [Uri]::UnescapeDataString(($lock.id -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''))
            if ($lock.properties.level -in @('CanNotDelete', 'ReadOnly') -and
                @($oldIds | Where-Object { $_ -eq $scope -or $_.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase) }).Count) {
                $operations += @{ Id = [Uri]::UnescapeDataString($lock.id); Actions = $lockActions }
            }
        }
        # 実行者のオブジェクトIDを、Azureへの要求に使っているトークンから取り出す。
        $payload = $script:accessToken.accessToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
        $objectId = ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload + '=' * ((4 - $payload.Length % 4) % 4))) | ConvertFrom-Json).oid

        # ---
        # 6. 拒否割り当て：サブスクリプションに効く拒否割り当てを全ページ読み、移行の操作を拒否するものを選ぶ。
        # 割り当ての範囲に操作先が含まれ、拒否する操作（actions）に当てはまり、除外する操作（notActions）に当てはまらないものを選ぶ。
        # 子の範囲に適用しない割り当ては、範囲と同じIDだけを対象にする。管理グループなど、サブスクリプションより上の範囲は全体に効く。
        # ---
        $url = "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.Authorization/denyAssignments?api-version=2022-04-01"
        while ($url) {
            $page = Invoke-ArmRequest -ResourceId $url
            foreach ($denyAssignment in $page.value) {
                $properties = $denyAssignment.properties
                $scope = ([string]$properties.scope).TrimEnd('/')
                $denied = @()
                $example = $null
                foreach ($operation in $operations) {
                    $covered = $operation.Id -eq $scope
                    if (-not $properties.doNotApplyToChildScopes) {
                        $covered = $covered -or $scope -notlike '/subscriptions/*' -or $operation.Id.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase)
                    }
                    if (-not $covered) {
                        continue
                    }
                    foreach ($action in $operation.Actions) {
                        $matched = @($properties.permissions | Where-Object {
                            $permission = $_
                            @($permission.actions | Where-Object { $action -like $_ }).Count -and -not @($permission.notActions | Where-Object { $action -like $_ }).Count
                        })
                        if ($matched.Count -and $action -notin $denied) {
                            $denied += $action
                            $example = $example ?? $operation.Id
                        }
                    }
                }
                if (-not $denied.Count) {
                    continue
                }

                # ---
                # 7. 拒否割り当て：拒否する相手に実行者が入るか判定する。
                # 全員（Everyone）か実行者本人が対象なら「拒否」、除外する相手に実行者本人がいれば対象外とする。
                # グループに実行者が入っているかはAzureの権限からは分からないため、対象・除外にグループがあれば「要確認」とする。
                # ---
                $excluded = @($properties.excludePrincipals)
                if ($objectId -in $excluded.id) {
                    continue
                }
                $principals = @($properties.principals)
                if ($everyone -in $principals.id -or $objectId -in $principals.id) {
                    $result = '拒否'
                    if (@($excluded | Where-Object type -eq 'Group').Count) {
                        $result = '要確認'
                    }
                }
                elseif (@($principals | Where-Object type -eq 'Group').Count) {
                    $result = '要確認'
                }
                else {
                    continue
                }
                $subscriptionDenies += [pscustomobject]@{
                    SubscriptionId = $subscriptionId
                    Result = $result
                    DenyAssignmentName = $properties.denyAssignmentName
                    DenyAssignmentId = $denyAssignment.id
                    Scope = $properties.scope
                    DeniedActions = $denied -join ', '
                    Example = $example
                    Description = $properties.description
                    IsSystemProtected = $properties.isSystemProtected
                }
            }
            $url = $page.nextLink
        }

        # ---
        # 8. ロックと拒否割り当ての両方を調べ終えたサブスクリプションの結果を、全体の結果へ加える。
        # ---
        $lockResults += $subscriptionLocks
        $denyResults += $subscriptionDenies
        Write-Host "${subscriptionId}: 移行に影響するロック $($subscriptionLocks.Count)件 / 移行の操作を拒否する割り当て $($subscriptionDenies.Count)件"
    }
    catch {
        # 調べられなかったサブスクリプションは警告し、ほかのサブスクリプションを調べ続ける。途中までの結果は、どちらのCSVにも含めない。
        $failedCount++
        Write-Warning "${subscriptionId}: 調べられませんでした / $($_.Exception.Message)"
    }
}

# ---
# 9. 結果を2つのCSVへ書き出し、件数を表示する。
# ---
$null = New-Item $OutputDirectory -ItemType Directory -Force
$lockCsv = Join-Path $OutputDirectory "locks_$environment.csv"
$denyCsv = Join-Path $OutputDirectory "deny_assignments_$environment.csv"
foreach ($csv in @(@{ Path = $lockCsv; Rows = $lockResults; Columns = $lockColumns }, @{ Path = $denyCsv; Rows = $denyResults; Columns = $denyColumns })) {
    if ($csv.Rows.Count) {
        $csv.Rows | Select-Object $csv.Columns | Export-Csv $csv.Path -Encoding utf8BOM
    }
    else {
        # 0件でも、見出しを残す。
        ($csv.Columns | ForEach-Object { "`"$_`"" }) -join ',' | Set-Content $csv.Path -Encoding utf8BOM
    }
}
Write-Host "移行に影響するロック: $($lockResults.Count)件 -> $lockCsv"
Write-Host "  うち実行者が外せない: $(@($lockResults | Where-Object CanRemove -ne 'できる').Count)件"
Write-Host "  うち付け直される可能性がある: $(@($lockResults | Where-Object Recreate -match '可能性').Count)件"
Write-Host "移行の操作を拒否する割り当て: $($denyResults.Count)件 -> $denyCsv"
Write-Host "  うち拒否: $(@($denyResults | Where-Object Result -eq '拒否').Count)件"
Write-Host "  うち要確認（グループ）: $(@($denyResults | Where-Object Result -eq '要確認').Count)件"
if ($failedCount) {
    Write-Warning "調べられなかったサブスクリプションが${failedCount}件あります。上の件数には含めていません。"
}
