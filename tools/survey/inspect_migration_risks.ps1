#Requires -Version 7.0
# 環境ごとのcommon_<環境名>.ps1をすべて読み込み、各環境の管理グループ配下の全サブスクリプションに、
# 移行スクリプトが取りこぼす・止まる・ほかの送信まで止める旧診断設定がないか調べる。
param(
    [string]$CommonDirectory = (Join-Path $PSScriptRoot '../../migration'),
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated')
)

# ---
# 準備：調べる送信先の種類と、移行スクリプトが調べるストレージの子サービスを決める。
# AzureへはGETだけを送り、設定は変更しない。
# ---
$ErrorActionPreference = 'Stop'
$otherDestinations = [ordered]@{
    storageAccountId = 'ストレージ'
    eventHubAuthorizationRuleId = 'Event Hub'
    serviceBusRuleId = 'Service Bus'
    marketplacePartnerId = 'パートナー'
}
# 移行スクリプトは、ストレージアカウントの種類ごとに下の子サービスだけを調べる。ここにない種類は4つとも調べる。
$allServices = @('blobServices', 'fileServices', 'queueServices', 'tableServices')
$coveredServices = @{
    BlobStorage = @('blobServices')
    BlockBlobStorage = @('blobServices')
    FileStorage = @('fileServices')
}
$commonFiles = @(Get-ChildItem $CommonDirectory -File -Filter 'common_*.ps1' -ErrorAction SilentlyContinue | Sort-Object Name)
if (-not $commonFiles.Count) {
    throw "common_<環境名>.ps1がありません: $CommonDirectory"
}
$null = New-Item $OutputDirectory -ItemType Directory -Force
$failedNames = @()
foreach ($commonFile in $commonFiles) {
    $environmentName = $commonFile.BaseName -replace '^common_', ''
    $rows = @()
    $targetIds = @()
    $subscriptionNames = @{}
    try {
        # ---
        # 1. この環境のcommon_<環境名>.ps1から、移行元のLog Analytics（$targetWorkspaceId）、管理グループ（$settings）と、
        # Azureへの要求処理を読み込む。CSVは読まない。
        # 管理グループ配下（子管理グループの配下も含む）のサブスクリプションのうち、状態がEnabledのものをすべて対象にする。
        # ---
        . $commonFile.FullName -SkipCsv
        # 管理グループとサブスクリプションの一覧は、この環境のHubサブスクリプションのトークンで読む。
        $subscriptionId = $settings.HubSubscriptionId
        $listPage = "https://management.azure.com/providers/Microsoft.Management/managementGroups/$($settings.ManagementGroup)/descendants?api-version=2020-05-01"
        while ($listPage) {
            $response = Invoke-ArmRequest -ResourceId $listPage
            foreach ($descendant in $response.value) {
                if ($descendant.id -match '^/subscriptions/([^/]+)$') {
                    $subscriptionNames[$Matches[1]] = $descendant.properties.displayName
                }
            }
            $listPage = $response.nextLink
        }
        $enabledIds = @()
        $listPage = 'https://management.azure.com/subscriptions?api-version=2022-12-01'
        while ($listPage) {
            $response = Invoke-ArmRequest -ResourceId $listPage
            $enabledIds += @($response.value | Where-Object { $_.state -eq 'Enabled' } | ForEach-Object { $_.subscriptionId })
            $listPage = $response.nextLink
        }
        $targetIds = @($subscriptionNames.Keys | Where-Object { $_ -in $enabledIds } | Sort-Object { $subscriptionNames[$_] })
        Write-Host "${environmentName}: 管理グループ $($settings.ManagementGroup) 配下の $($targetIds.Count) サブスクリプションを調べます。"
        if ($targetIds.Count -ne $subscriptionNames.Count) {
            Write-Host "状態がEnabledでない $($subscriptionNames.Count - $targetIds.Count) サブスクリプションは調べません。"
        }
    }
    catch {
        # この環境を調べられなかったことを結果に残し、次の環境へ進む。
        $failedNames += $environmentName
        $rows += [pscustomobject][ordered]@{
            SubscriptionId = ''
            SubscriptionName = ''
            Check = '調査失敗'
            ResourceId = ''
            SettingName = ''
            Detail = $_.Exception.Message
        }
        Write-Host "${environmentName}: 調べられません。$($_.Exception.Message)"
    }
    foreach ($subscriptionId in $targetIds) {
        $found = @()
        try {
            # ---
            # 2. 診断設定を調べるリソースのIDと地域を集める。
            # ストレージの子サービスは4つとも加え、移行スクリプトが調べるもの（Covered）と調べないものを分ける。
            # ---
            $resources = @()
            $resourcePage = "https://management.azure.com/subscriptions/$subscriptionId/resources?api-version=2021-04-01"
            while ($resourcePage) {
                $page = Invoke-ArmRequest -ResourceId $resourcePage
                foreach ($resource in $page.value) {
                    $resources += @{ Id = $resource.id; Location = $resource.location; Covered = $true }
                    if ($resource.type -eq 'Microsoft.Storage/storageAccounts') {
                        foreach ($service in $allServices) {
                            $resources += @{
                                Id = "$($resource.id)/$service/default"
                                Location = $resource.location
                                Covered = $service -in ($coveredServices[[string]$resource.kind] ?? $allServices)
                            }
                        }
                    }
                    if ($resource.type -eq 'Microsoft.Cache/redisEnterprise') {
                        $databasePage = "https://management.azure.com$($resource.id)/databases?api-version=2025-04-01"
                        while ($databasePage) {
                            $databases = Invoke-ArmRequest -ResourceId $databasePage
                            foreach ($database in $databases.value) {
                                $resources += @{ Id = $database.id; Location = $resource.location; Covered = $true }
                            }
                            $databasePage = $databases.nextLink
                        }
                    }
                }
                $resourcePage = $page.nextLink
            }

            # ---
            # 3. 各リソースの診断設定を並列で読み、移行元のLog Analyticsへ送る旧設定を取り出す。
            # 診断非対応のリソースは飛ばす。読めなかったリソースは結果に残し、ほかのリソースは調べ続ける。
            # ---
            $accessToken = $script:accessToken
            $sourceWorkspace = $targetWorkspaceId
            $listedSettings = @($resources | ForEach-Object -Parallel {
                $result = @{ Resource = $_; Sources = @(); Error = '' }
                try {
                    # 並列処理でもAPIを呼べるよう、共通関数とこのサブスクリプションのトークンを用意する。
                    . $using:commonScript -SkipCsv
                    $subscriptionId = $using:subscriptionId
                    $script:accessToken = $using:accessToken
                    $script:tokenSubscription = $subscriptionId
                    $response = Invoke-ArmRequest -ResourceId "$($_.Id)$diagnosticPath" -ApiVersion $apiVersions.Diagnostic
                    $result.Sources = @($response.value | Where-Object { $_.properties.workspaceId -eq $using:sourceWorkspace })
                }
                catch {
                    if (($_.Exception.Message + $_.ErrorDetails.Message) -notmatch 'ResourceTypeNotSupported') {
                        $result.Error = $_.Exception.Message
                    }
                }
                $result
            } -ThrottleLimit $parallelLimit)

            # ---
            # 4. 旧設定ごとに、取りこぼし・保持期間・ほかの送信先を調べる。
            # 取りこぼす旧設定は移行スクリプトが触らないため、保持期間とほかの送信先は調べない。
            # ---
            $sourceResources = @()
            foreach ($listed in @($listedSettings | Sort-Object { $_.Resource.Id })) {
                if ($listed.Error) {
                    $found += @{ Check = '調査失敗'; ResourceId = $listed.Resource.Id; SettingName = ''; Detail = $listed.Error }
                }
                foreach ($source in $listed.Sources) {
                    if (-not $listed.Resource.Covered) {
                        $found += @{
                            Check = '取りこぼし'
                            ResourceId = $listed.Resource.Id
                            SettingName = $source.name
                            Detail = '移行スクリプトが調べない子サービスにあるため、移行も削除もされない'
                        }
                        continue
                    }
                    # 有効な保持期間（1日以上）を持つ診断設定は、Azureが新規作成を拒否するため、複製できない。
                    $days = @(@($source.properties.logs) + @($source.properties.metrics) |
                        Where-Object { $_.retentionPolicy.enabled -and $_.retentionPolicy.days -gt 0 } |
                        ForEach-Object { [int]$_.retentionPolicy.days } | Sort-Object -Unique)
                    if ($days.Count) {
                        $found += @{
                            Check = '保持期間'
                            ResourceId = $listed.Resource.Id
                            SettingName = $source.name
                            Detail = "保持期間が有効（$($days -join '・')日）のため、step1で新しい診断設定を作成できない"
                        }
                    }
                    # 新しい診断設定は新しい保存先だけへ送るため、旧設定を削除すると、ほかの送信先への送信も止まる。
                    $others = @($otherDestinations.Keys | Where-Object { $source.properties.$_ } | ForEach-Object { $otherDestinations[$_] })
                    if ($others.Count) {
                        $found += @{
                            Check = 'ほかの送信先'
                            ResourceId = $listed.Resource.Id
                            SettingName = $source.name
                            Detail = "$($others -join '・')へも送っているため、step3で旧設定を削除すると、その送信も止まる"
                        }
                    }
                }
                if ($listed.Sources.Count -and $listed.Resource.Covered) {
                    $sourceResources += $listed.Resource
                }
            }

            # ---
            # 5. 旧設定があるリソースの地域で、Defender for Storageの設定を扱えるか調べる。
            # 移行スクリプトは、CSVにストレージ名があると、旧設定があるリソースと同じ地域にストレージを作り、そのDefender設定を無効にする。
            # ---
            if ($sourceResources.Count) {
                $provider = Invoke-ArmRequest "/subscriptions/$subscriptionId/providers/Microsoft.Security" -ApiVersion '2021-04-01'
                $supportedLocations = @(($provider.resourceTypes | Where-Object { $_.resourceType -eq 'defenderForStorageSettings' }).locations |
                    Where-Object { $_ } | ForEach-Object { ($_ -replace '\s', '').ToLowerInvariant() })
                if (-not $supportedLocations.Count) {
                    throw 'Defender for Storageの設定を扱える地域を取得できません。'
                }
                foreach ($resource in $sourceResources) {
                    # 地域のないリソースとグローバルリソースのログは、移行スクリプトと同じく東日本のストレージへ送る。
                    $resourceLocation = ([string]$resource.Location -replace '\s', '').ToLowerInvariant()
                    if (-not $resourceLocation -or $resourceLocation -eq 'global') {
                        $resourceLocation = 'japaneast'
                    }
                    if ($resourceLocation -notin $supportedLocations) {
                        $found += @{
                            Check = '保存先を作れない地域'
                            ResourceId = $resource.Id
                            SettingName = ''
                            Detail = "$resourceLocation ではDefender for Storageの設定を扱えないため、CSVにストレージ名があるとstep1が止まる"
                        }
                    }
                }
            }
        }
        catch {
            # このサブスクリプションを調べられなかったことを結果に残し、次のサブスクリプションへ進む。
            $failedNames += "$environmentName $subscriptionId"
            $found += @{ Check = '調査失敗'; ResourceId = ''; SettingName = ''; Detail = $_.Exception.Message }
        }
        foreach ($item in $found) {
            $rows += [pscustomobject][ordered]@{
                SubscriptionId = $subscriptionId
                SubscriptionName = $subscriptionNames[$subscriptionId]
                Check = $item.Check
                ResourceId = $item.ResourceId
                SettingName = $item.SettingName
                Detail = $item.Detail
            }
        }
        $counts = @($found | Group-Object { $_.Check } | ForEach-Object { "$($_.Name) $($_.Count)件" })
        Write-Host "$($subscriptionNames[$subscriptionId]) ($subscriptionId): $(if ($counts.Count) { $counts -join '、' } else { '該当なし' })"
    }

    # ---
    # 6. この環境で該当した旧設定の一覧をCSVへ書き出し、種類ごとの合計を表示する。
    # ---
    $resultPath = Join-Path $OutputDirectory "migration_risks_$environmentName.csv"
    if ($rows.Count) {
        $rows | Export-Csv $resultPath -Encoding utf8BOM -UseQuotes Always
    }
    else {
        Set-Content $resultPath '"SubscriptionId","SubscriptionName","Check","ResourceId","SettingName","Detail"' -Encoding utf8BOM
    }
    $totals = @($rows | Group-Object Check | ForEach-Object { "$($_.Name) $($_.Count)件" })
    Write-Host "${environmentName}の合計: $(if ($totals.Count) { $totals -join '、' } else { '該当なし' })"
    Write-Host "結果: $resultPath"
}
if ($failedNames.Count) {
    throw '調べられなかった環境またはサブスクリプションがあります。結果のCSVを確認してください。'
}
