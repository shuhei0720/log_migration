#Requires -Version 7.0
param([string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated'))

# ---
# 準備：移行スクリプトのcommon.ps1から、targets.csvの対象一覧（$targets）と、旧設定を集める処理（Get-MigrationPlan）を読み込む。
# AzureへはGETだけを送り、ロックや設定は変更しない。
# ---
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../migration/common.ps1')
$columns = @('SubscriptionId', 'LockId', 'Level', 'ScopeType', 'Blocks', 'OldSettingCount', 'Example', 'CanRemove', 'Recreate', 'Notes', 'Owners')
$results = @()
$failedCount = 0
# ポリシーの定義は、同じ管理グループのサブスクリプションで共通のため、一度読んだものは読み直さない。
$policyDefinitions = @{}

foreach ($target in $targets) {
    $subscriptionId = $target.SubscriptionId
    try {
        # ---
        # 1. 移行で変更する対象のIDを集める。
        # 旧設定（step3で削除、切り戻しで復元）は、移行と同じGet-MigrationPlanで集める。新しい診断設定・DCR関連付けも同じリソースに作る。
        # 保存先（Log Analytics・ストレージ・DCR）は保存先のリソースグループに作る。適用除外はサブスクリプションに作るため、親のロックで調べられる。
        # ---
        $plan = Get-MigrationPlan -Target $target -OnlyOldSettings
        $oldIds = @($plan.OldSettings.Id | ForEach-Object { [Uri]::UnescapeDataString($_) })
        $targetIds = @($oldIds) + "/subscriptions/$subscriptionId/resourceGroups/$($target.ResourceGroup)" + $target.WorkspaceId

        # ---
        # 2. サブスクリプションのロックを全ページ読み、対象のIDか、その親（リソース・リソースグループ・サブスクリプション）に付いたロックを選ぶ。
        # 削除ロックはstep3の旧設定の削除と切り戻しの新設定の削除を、読み取り専用ロックはすべての変更を止める。
        # ---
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
        $lockPolicies = $null
        $permissions = @{}
        $deployments = @{}
        $count = 0
        foreach ($lock in $locks) {
            $level = $lock.properties.level
            $lockScope = $lock.id -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''
            $scope = [Uri]::UnescapeDataString($lockScope)
            $covered = @($targetIds | Where-Object { $_ -eq $scope -or $_.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase) })
            if ($level -notin @('CanNotDelete', 'ReadOnly') -or -not $covered.Count) {
                continue
            }
            $count++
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
            # 3. 実行者がロックを外して付け直せるか、ロックの場所での実行者の権限から判定する。
            # 拒否割り当ては含まないため、inspect_deny_assignments.ps1で調べる。
            # ---
            if (-not $permissions.ContainsKey($lockScope)) {
                $permissions[$lockScope] = @((Invoke-ArmRequest "$lockScope/providers/Microsoft.Authorization/permissions" -ApiVersion '2022-04-01').value)
            }
            $missing = @(foreach ($action in @('Microsoft.Authorization/locks/delete', 'Microsoft.Authorization/locks/write')) {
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
            # 4. 外した後に自動で付け直される手がかりを探す。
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

            $results += [pscustomobject]@{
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
        Write-Host "${subscriptionId}: 移行に影響するロック ${count}件"
    }
    catch {
        # 調べられなかったサブスクリプションは警告し、ほかのサブスクリプションを調べ続ける。
        $failedCount++
        Write-Warning "${subscriptionId}: 調べられませんでした / $($_.Exception.Message)"
    }
}

# ---
# 5. 結果をCSVへ書き出し、外せないロックと付け直される可能性のあるロックの件数を表示する。
# ---
$null = New-Item $OutputDirectory -ItemType Directory -Force
$path = Join-Path $OutputDirectory "locks_$environment.csv"
if ($results.Count) {
    $results | Select-Object $columns | Export-Csv $path -Encoding utf8BOM
}
else {
    # 0件でも、見出しを残す。
    ($columns | ForEach-Object { "`"$_`"" }) -join ',' | Set-Content $path -Encoding utf8BOM
}
Write-Host "移行に影響するロック: $($results.Count)件 -> $path"
Write-Host "  うち実行者が外せない: $(@($results | Where-Object CanRemove -ne 'できる').Count)件"
Write-Host "  うち付け直される可能性がある: $(@($results | Where-Object Recreate -match '可能性').Count)件"
if ($failedCount) {
    Write-Warning "調べられなかったサブスクリプションが${failedCount}件あります。上の件数には含めていません。"
}
