#Requires -Version 7.0
param([string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated'))

# ---
# 準備：移行スクリプトのcommon.ps1から、targets.csvの対象一覧（$targets）と、旧設定を集める処理（Get-MigrationPlan）を読み込む。
# AzureへはGETだけを送り、拒否割り当てや設定は変更しない。
# ---
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../migration/common.ps1')
$columns = @('SubscriptionId', 'Result', 'DenyAssignmentName', 'DenyAssignmentId', 'Scope', 'DeniedActions', 'Example', 'Description', 'IsSystemProtected')
$everyone = '00000000-0000-0000-0000-000000000000'
$lockActions = @('Microsoft.Authorization/locks/delete', 'Microsoft.Authorization/locks/write')
$results = @()
$failedCount = 0

foreach ($target in $targets) {
    $subscriptionId = $target.SubscriptionId
    try {
        # ---
        # 1. 移行で変更する対象と操作を集める。
        # 旧設定は、移行と同じGet-MigrationPlanで集める。step3で削除し、切り戻しで書き戻す。新しい設定も同じリソースに作り、切り戻しで削除する。
        # 保存先はリソースグループに作り、適用除外はサブスクリプションに作る。
        # 旧設定に効くロックは、step3で外して付け直すため、ロックの削除・作成も加える。
        # ---
        $plan = Get-MigrationPlan -Target $target -OnlyOldSettings
        $resourceGroupId = "/subscriptions/$subscriptionId/resourceGroups/$($target.ResourceGroup)"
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
        $oldIds = @($plan.OldSettings.Id | ForEach-Object { [Uri]::UnescapeDataString($_) })
        $url = "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.Authorization/locks?api-version=2020-05-01"
        while ($url) {
            $page = Invoke-ArmRequest -ResourceId $url
            foreach ($lock in $page.value) {
                $scope = [Uri]::UnescapeDataString(($lock.id -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''))
                if ($lock.properties.level -in @('CanNotDelete', 'ReadOnly') -and
                    @($oldIds | Where-Object { $_ -eq $scope -or $_.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase) }).Count) {
                    $operations += @{ Id = [Uri]::UnescapeDataString($lock.id); Actions = $lockActions }
                }
            }
            $url = $page.nextLink
        }
        # 実行者のオブジェクトIDを、Azureへの要求に使っているトークンから取り出す。
        $payload = $script:accessToken.accessToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
        $objectId = ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload + '=' * ((4 - $payload.Length % 4) % 4))) | ConvertFrom-Json).oid

        # ---
        # 2. サブスクリプションに効く拒否割り当てを全ページ読み、移行の操作を拒否するものを選ぶ。
        # 割り当ての範囲に操作先が含まれ、拒否する操作（actions）に当てはまり、除外する操作（notActions）に当てはまらないものを選ぶ。
        # 子の範囲に適用しない割り当ては、範囲と同じIDだけを対象にする。管理グループなど、サブスクリプションより上の範囲は全体に効く。
        # ---
        $count = 0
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
                # 3. 拒否する相手に実行者が入るか判定する。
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
                $count++
                $results += [pscustomobject]@{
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
        Write-Host "${subscriptionId}: 移行の操作を拒否する割り当て ${count}件"
    }
    catch {
        # 調べられなかったサブスクリプションは警告し、ほかのサブスクリプションを調べ続ける。
        $failedCount++
        Write-Warning "${subscriptionId}: 調べられませんでした / $($_.Exception.Message)"
    }
}

# ---
# 4. 結果をCSVへ書き出し、拒否・要確認の件数を表示する。
# ---
$null = New-Item $OutputDirectory -ItemType Directory -Force
$path = Join-Path $OutputDirectory "deny_assignments_$environment.csv"
if ($results.Count) {
    $results | Select-Object $columns | Export-Csv $path -Encoding utf8BOM
}
else {
    # 0件でも、見出しを残す。
    ($columns | ForEach-Object { "`"$_`"" }) -join ',' | Set-Content $path -Encoding utf8BOM
}
Write-Host "移行の操作を拒否する割り当て: $($results.Count)件 -> $path"
Write-Host "  うち拒否: $(@($results | Where-Object Result -eq '拒否').Count)件"
Write-Host "  うち要確認（グループ）: $(@($results | Where-Object Result -eq '要確認').Count)件"
if ($failedCount) {
    Write-Warning "調べられなかったサブスクリプションが${failedCount}件あります。上の件数には含めていません。"
}
