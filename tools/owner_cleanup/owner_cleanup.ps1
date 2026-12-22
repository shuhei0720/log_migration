#Requires -Version 7.0
param(
    [Parameter(Mandatory)][ValidateSet('Remove', 'Delete', 'Restore', 'Check')][string]$Action,
    # 作業するサブスクリプションのID。複数は'Sub ID 1', 'Sub ID 2'のように指定する。
    [Parameter(Mandatory)][string[]]$SubscriptionIds,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated')
)

# ---
# 準備：移行スクリプトのcommon.ps1から、Azureへの要求処理と、旧設定を見分ける値（移行元のLog Analytics、旧DCRのID）を読み込む。
# targets.csvは使わない。ハブの権限がなくても動くよう、旧設定はハブの旧DCRではなく、サブスクリプションの中から探す。
#   旧診断設定：リソース（ストレージの子サービス、Redisの子データベースを含む）の診断設定のうち、送信先が移行元のLog Analyticsのもの
#   旧DCRの関連付け：VM・VMSS・Arcのマシンの関連付けのうち、参照先が旧DCRのもの
# 記録はmigration/records/<環境>/owner/<Sub ID>.jsonに置く。外したロックと、削除した旧設定の値を残す。
# ロックをすべて戻したら、記録をrestored/へ移す。
# ---
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../migration/common.ps1') -SkipCsv
$lockApiVersion = '2020-05-01'
$ownerDirectory = Join-Path $recordDirectory 'owner'
$machineTypes = @('Microsoft.Compute/virtualMachines', 'Microsoft.Compute/virtualMachineScaleSets', 'Microsoft.HybridCompute/machines')
$results = @()
# 指定したIDが空・重複・Sub IDの形でない場合は、Azureへ問い合わせる前に止める。
if ($SubscriptionIds.Count -eq 0 -or @($SubscriptionIds | Where-Object { $_ -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$' }).Count -or
    @($SubscriptionIds | Sort-Object -Unique).Count -ne $SubscriptionIds.Count) {
    throw 'Sub IDを、重複なく指定してください。'
}

foreach ($subscriptionId in $SubscriptionIds) {
    $resourceId = ''
    try {
        # ---
        # 1. 前回の記録を読み、同じ環境・移行元・サブスクリプションの記録か確かめる。
        # ---
        $path = Join-Path $ownerDirectory "$subscriptionId.json"
        $context = @{ Environment = $environment; SourceWorkspace = $targetWorkspaceId; OldDcrIds = $oldDcrIds; SubscriptionId = $subscriptionId }
        $record = $null
        if (Test-Path $path) {
            $record = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
            if (-not (Test-Configuration $record.Context $context -Exact) -or $record.Locks -isnot [array] -or $record.OldSettings -isnot [array]) {
                throw "記録と環境・サブスクリプションが一致しません: $path"
            }
            foreach ($item in @($record.Locks) + @($record.OldSettings)) {
                if ($item.Id -notlike "/subscriptions/$subscriptionId/*") {
                    throw "記録のIDが対象Sub以外です: $($item.Id)"
                }
            }
        }

        # ---
        # 2. サブスクリプションが有効（Enabled）か確かめる。書き込む操作では、トークンにMFAがあるかも確かめる。
        # ---
        $subscriptionState = (Invoke-ArmRequest "/subscriptions/$subscriptionId" -ApiVersion '2022-12-01').state
        if ($subscriptionState -ne 'Enabled') {
            throw "サブスクリプションが有効ではありません（キャンセル済みなど）: $subscriptionState"
        }
        if ($Action -ne 'Check') {
            $payload = $script:accessToken.accessToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
            $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload + '=' * ((4 - $payload.Length % 4) % 4))) | ConvertFrom-Json
            if ($claims.idtyp -eq 'user' -and 'mfa' -notin @($claims.amr) -and 'p1' -notin @($claims.acrs)) {
                throw 'Azureへの書き込みに必要なMFAがトークンにありません。MFAを完了してaz loginし直してください。'
            }
        }

        if ($Action -ne 'Restore') {
            # ---
            # 3. 旧設定を探す。リソースの一覧から、診断設定を調べるリソースと、関連付けを調べるマシンを集める。
            # ---
            $resourceIds = @()
            $machineIds = @()
            $resourcePage = "https://management.azure.com/subscriptions/$subscriptionId/resources?api-version=2021-04-01"
            while ($resourcePage) {
                $page = Invoke-ArmRequest -ResourceId $resourcePage
                foreach ($resource in $page.value) {
                    $resourceIds += $resource.id
                    if ($resource.type -in $machineTypes) {
                        $machineIds += $resource.id
                    }
                    if ($resource.type -eq 'Microsoft.Storage/storageAccounts') {
                        # アカウントの種類に合わせ、存在するBlob・File・Queue・Tableサービスだけを加える。
                        $services = switch ($resource.kind) {
                            'BlobStorage' { 'blobServices' }
                            'BlockBlobStorage' { 'blobServices' }
                            'FileStorage' { 'fileServices' }
                            default { @('blobServices', 'fileServices', 'queueServices', 'tableServices') }
                        }
                        foreach ($service in $services) {
                            $resourceIds += "$($resource.id)/$service/default"
                        }
                    }
                    if ($resource.type -eq 'Microsoft.Cache/redisEnterprise') {
                        $databasePage = "https://management.azure.com$($resource.id)/databases?api-version=2025-04-01"
                        while ($databasePage) {
                            $databases = Invoke-ArmRequest -ResourceId $databasePage
                            $resourceIds += @($databases.value.id)
                            $databasePage = $databases.nextLink
                        }
                    }
                }
                $resourcePage = $page.nextLink
            }
            # 診断設定と関連付けの一覧を、最大$parallelLimit件同時に読む。診断非対応のリソースは飛ばす。
            $accessToken = $script:accessToken
            $listed = @(@($resourceIds | ForEach-Object { @{ Id = $_; Path = $diagnosticPath; Kind = 'Diagnostic' } }) +
                @($machineIds | ForEach-Object { @{ Id = $_; Path = $associationPath; Kind = 'Association' } }) | ForEach-Object -Parallel {
                $result = @{ ResourceId = $_.Id; Kind = $_.Kind; Settings = @(); Error = '' }
                try {
                    . $using:commonScript -SkipCsv
                    $subscriptionId = $using:subscriptionId
                    $script:accessToken = $using:accessToken
                    $script:tokenSubscription = $subscriptionId
                    $version = if ($_.Kind -eq 'Diagnostic') { '2021-05-01-preview' } else { '2022-06-01' }
                    # 一覧が複数ページに分かれる場合は、続き（nextLink）も読む。
                    $page = "https://management.azure.com$($_.Id)$($_.Path)?api-version=$version"
                    while ($page) {
                        $response = Invoke-ArmRequest -ResourceId $page
                        $result.Settings += @($response.value)
                        $page = $response.nextLink
                    }
                }
                catch {
                    if (($_.Exception.Message + $_.ErrorDetails.Message) -notmatch 'ResourceTypeNotSupported') {
                        $result.Error = "$($_.Exception.Message)"
                    }
                }
                $result
            } -ThrottleLimit $parallelLimit)
            if ($listed.Count -ne $resourceIds.Count + $machineIds.Count) {
                throw '診断設定・関連付けの調査結果が不足しています。'
            }
            foreach ($failed in @($listed | Where-Object Error)) {
                throw "診断設定・関連付けを調査できません: $($failed.Error)"
            }
            # 関連付けを先に、診断設定を後にする（正本のstep3と同じ順番）。IDの形も正本と同じにする。
            $oldSettings = @()
            foreach ($kind in @('Association', 'Diagnostic')) {
                foreach ($entry in @($listed | Where-Object Kind -eq $kind)) {
                    foreach ($setting in $entry.Settings) {
                        if ($kind -eq 'Diagnostic' -and $setting.properties.workspaceId -eq $targetWorkspaceId) {
                            $oldSettings += @{ Id = "$($entry.ResourceId)$diagnosticPath/$([Uri]::EscapeDataString($setting.name))"; Kind = $kind; Body = Get-WritableBody -Resource $setting -Kind $kind }
                        }
                        if ($kind -eq 'Association' -and $setting.properties.dataCollectionRuleId -in $oldDcrIds) {
                            $oldSettings += @{ Id = $setting.id; Kind = $kind; Body = Get-WritableBody -Resource $setting -Kind $kind }
                        }
                    }
                }
            }
            $oldScopes = @($oldSettings.Id | ForEach-Object { [Uri]::UnescapeDataString($_) })
        }

        if ($Action -eq 'Check') {
            # ---
            # 4. 確認：旧設定が残っている、またはロックを外したまま（記録が残っている）ならNGにする。Azureへは読み取りだけ。
            # ---
            foreach ($old in $oldSettings) {
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = $old.Id; Kind = $old.Kind; Result = 'NG'; Detail = '旧設定が残っている。Deleteで削除する' }
            }
            foreach ($lock in $record.Locks) {
                $current = Get-WritableBody (Invoke-ArmRequest $lock.Id -ApiVersion $lockApiVersion -Optional) 'Lock'
                $detail = '外したまま。Restoreで戻す'
                if ($current -and (Test-Configuration $current $lock.Body -Exact)) {
                    $detail = '戻っているが記録が残っている。Restoreで記録を片付ける'
                }
                elseif ($current) {
                    $detail = '記録と別の値のロックがある。値を確かめて、記録と同じにするか削除してから、Restoreする'
                }
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = $lock.Id; Kind = 'Lock'; Result = 'NG'; Detail = $detail }
            }
            if (-not $oldSettings.Count -and -not $record.Locks.Count) {
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = ''; Kind = ''; Result = 'OK'; Detail = '旧設定なし。外したままのロックなし' }
            }
            continue
        }

        if ($Action -in @('Remove', 'Delete')) {
            # ---
            # 5. 基盤側の事前準備（ポリシーの適用除外）が済んでいるか確かめる。
            # 済んでいないと、旧設定を削除しても、ポリシーが作り直すため、ロックを外す前に止める。
            # 適用除外はサブスクリプションに作るため、読むにはサブスクリプションの閲覧権限が要る。
            # ---
            foreach ($assignment in $policyAssignments) {
                $exemptionId = "/subscriptions/$subscriptionId$($assignment.ExemptionPath)"
                try {
                    $exemption = Invoke-ArmRequest $exemptionId -ApiVersion $apiVersions.Exemption -Optional
                }
                catch {
                    if (($_.Exception.Message + $_.ErrorDetails.Message) -match 'AuthorizationFailed') {
                        throw "基盤側の事前準備（ポリシーの適用除外）を確認する権限がありません。サブスクリプションの閲覧者以上の権限で実行してください: $exemptionId"
                    }
                    throw
                }
                if (-not $exemption) {
                    throw "基盤側の事前準備（ポリシーの適用除外）が済んでいません。基盤担当へ連絡してください: $exemptionId"
                }
            }
        }

        if ($Action -eq 'Remove') {
            # ---
            # 6. 外す：旧設定か、その親（リソース・リソースグループ・サブスクリプション）に付いた削除ロック・読み取り専用ロックを選ぶ。
            # 種類を確認できないロックがあれば、このサブスクリプションのロックは1件も外さない。
            # ---
            $locks = @()
            $url = "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.Authorization/locks?api-version=$lockApiVersion"
            while ($url) {
                $page = Invoke-ArmRequest -ResourceId $url
                if ($page.value -isnot [array]) {
                    throw "ロック一覧を取得できません: $url"
                }
                foreach ($lock in $page.value) {
                    $scope = [Uri]::UnescapeDataString(($lock.id -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''))
                    if ($lock.properties.level -eq 'NotSpecified' -or
                        -not @($oldScopes | Where-Object { $_ -eq $scope -or $_.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase) }).Count) {
                        continue
                    }
                    if ($lock.properties.level -notin @('CanNotDelete', 'ReadOnly')) {
                        throw "ロックの種類を確認できないため、ロックを外しません: $($lock.properties.level) $($lock.id)"
                    }
                    $locks += $lock
                }
                $url = $page.nextLink
            }

            # ---
            # 7. 外す前に、ロックの定義（種類・メモ・所有者）を記録へ書く。一時ファイルへ書き終えてから置き換える。
            # 記録が残っている場合は、最初に記録した定義を残し、新しく見つかったロックだけを加える。
            # 外すロックがなくても記録を作り、Restoreで「外したロックなし」と「記録がない」を見分けられるようにする。
            # ---
            $recordChanged = -not $record
            if (-not $record) {
                $record = @{ Context = $context; Locks = @(); OldSettings = @() }
            }
            $newLocks = @($locks | Where-Object { $_.id -notin @($record.Locks.Id) })
            if ($newLocks.Count -or $recordChanged) {
                $record.Locks = @($record.Locks) + @($newLocks | ForEach-Object { @{ Id = $_.id; Body = Get-WritableBody $_ 'Lock' } })
                $null = New-Item $ownerDirectory -ItemType Directory -Force
                [IO.File]::WriteAllText("$path.tmp", (ConvertTo-Json $record -Depth 20), [Text.Encoding]::UTF8)
                if (Test-Path $path) { [IO.File]::Replace("$path.tmp", $path, [NullString]::Value) } else { [IO.File]::Move("$path.tmp", $path) }
            }

            # ---
            # 8. ロックを外し、読み直して無くなったことを確かめる。外した直後は外す前の内容が返ることがあるため、10秒ずつ6回まで読み直す。
            # ---
            foreach ($lock in $locks) {
                $resourceId = $lock.id
                $saved = @($record.Locks | Where-Object Id -eq $lock.id)[0]
                $null = Invoke-ArmRequest $lock.id -Method Delete -ApiVersion $lockApiVersion -Optional
                $remaining = $true
                foreach ($attempt in 1..6) {
                    if (-not (Invoke-ArmRequest $lock.id -ApiVersion $lockApiVersion -Optional)) {
                        $remaining = $false
                        break
                    }
                    Start-Sleep -Seconds 10
                }
                if ($remaining) {
                    throw "ロックを外した後も残っています: $($lock.id)"
                }
                $detail = '外した'
                if (-not (Test-Configuration (Get-WritableBody $lock 'Lock') $saved.Body -Exact)) {
                    $detail = '外した。作業中に別の値で付け直されていたため、戻すときは最初に記録した値を使う'
                }
                if ($lock.id -match '^/subscriptions/[^/]+/providers/Microsoft\.Authorization/locks/') {
                    $operation = if ($lock.properties.level -eq 'ReadOnly') { '変更・削除' } else { '削除' }
                    $detail += "。サブスクリプション全体のロックのため、戻すまでサブスクリプション内のリソースを$($operation)できる"
                }
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = $lock.id; Kind = 'Lock'; Result = 'OK'; Detail = $detail }
            }
            $resourceId = ''
            if (-not $locks.Count) {
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = ''; Kind = 'Lock'; Result = 'OK'; Detail = '外すロックなし' }
            }
            continue
        }

        if ($Action -eq 'Delete') {
            # ---
            # 9. 削除する前に、旧設定に効くロックがないことを確かめ、削除する直前の旧設定の値を記録へ書く。
            # ロックがあれば、1件も削除せずに止める。先にRemoveでロックを外す。
            # ---
            try {
                Assert-NoMigrationLock -SubscriptionId $subscriptionId -ResourceIds @($oldSettings.Id)
            }
            catch {
                throw "$($_.Exception.Message) 先にRemoveでロックを外してください。"
            }
            if (-not $record) {
                $record = @{ Context = $context; Locks = @(); OldSettings = @() }
            }
            $recordChanged = $false
            foreach ($old in $oldSettings) {
                $saved = @($record.OldSettings | Where-Object Id -eq $old.Id)
                if (-not $saved.Count) {
                    $record.OldSettings = @($record.OldSettings) + @($old)
                    $recordChanged = $true
                }
                elseif (-not (Test-Configuration $saved[0].Body $old.Body -Exact)) {
                    $saved[0].Body = $old.Body
                    $recordChanged = $true
                }
            }
            if ($recordChanged) {
                $null = New-Item $ownerDirectory -ItemType Directory -Force
                [IO.File]::WriteAllText("$path.tmp", (ConvertTo-Json $record -Depth 40), [Text.Encoding]::UTF8)
                if (Test-Path $path) { [IO.File]::Replace("$path.tmp", $path, [NullString]::Value) } else { [IO.File]::Move("$path.tmp", $path) }
            }

            # ---
            # 10. 旧DCRの関連付け、旧診断設定の順に削除し、読み直して無くなったことを確かめる。
            # 1件でも削除できなければ、このサブスクリプションの残りの削除を止める。
            # ---
            foreach ($old in $oldSettings) {
                $resourceId = $old.Id
                $version = if ($old.Kind -eq 'Diagnostic') { '2021-05-01-preview' } else { '2022-06-01' }
                $null = Invoke-ArmRequest $old.Id -Method Delete -ApiVersion $version -Optional
                $remaining = $true
                foreach ($attempt in 1..6) {
                    if (-not (Invoke-ArmRequest $old.Id -ApiVersion $version -Optional)) {
                        $remaining = $false
                        break
                    }
                    Start-Sleep -Seconds 10
                }
                if ($remaining) {
                    throw "旧設定を削除した後も残っています: $($old.Id)"
                }
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = $old.Id; Kind = $old.Kind; Result = 'OK'; Detail = '削除した' }
            }
            $resourceId = ''
            if (-not $oldSettings.Count) {
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = ''; Kind = ''; Result = 'OK'; Detail = '削除する旧設定なし' }
            }
            continue
        }

        # ---
        # 11. 戻す：記録したロックを、記録した定義で作り、読み直して一致を確かめる。作った直後は10秒ずつ6回まで読み直す。
        # 同じ定義のロックがすでにあれば作り直さない。別の値に変わっていれば、上書きせずNGにする。
        # 作れず、ロックの場所（リソース・リソースグループ）が作業中に削除されていた場合は、戻す先がないため飛ばす。
        # ---
        if (-not $record) {
            throw "記録がありません。Removeを実行したPC・フォルダで実行してください: $path"
        }
        $ok = $true
        foreach ($lock in $record.Locks) {
            $resourceId = $lock.Id
            $row = [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = $lock.Id; Kind = 'Lock'; Result = 'OK'; Detail = '戻した' }
            $current = Get-WritableBody (Invoke-ArmRequest $lock.Id -ApiVersion $lockApiVersion -Optional) 'Lock'
            if ($current) {
                $row.Detail = '戻し済み'
                if (-not (Test-Configuration $current $lock.Body -Exact)) {
                    $row.Result = 'NG'
                    $row.Detail = '作業中に別の値のロックが付けられたため、上書きしない。値を確かめて、記録と同じにするか削除してから、もう一度Restoreする'
                    $ok = $false
                }
                $results += $row
                continue
            }
            try {
                $null = Invoke-ArmRequest $lock.Id -Method Put -ApiVersion $lockApiVersion -Body $lock.Body
            }
            catch {
                $scope = $lock.Id -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''
                $removed = $false
                if ($scope -match '^/subscriptions/[^/]+/resourceGroups/[^/]+$') {
                    $removed = -not (Invoke-ArmRequest $scope -ApiVersion $apiVersions.Group -Optional)
                }
                elseif ($scope -match '^/subscriptions/([^/]+)/resourceGroups/[^/]+/providers/([^/]+/[^/]+)/[^/]+') {
                    # 子リソースのロックは、上位のリソースがサブスクリプションのリソース一覧にあるかで調べる。
                    $topId = $Matches[0]
                    $ids = @()
                    $resourcePage = "https://management.azure.com/subscriptions/$($Matches[1])/resources?api-version=2021-04-01&`$filter=" + [uri]::EscapeDataString("resourceType eq '$($Matches[2])'")
                    while ($resourcePage) {
                        $page = Invoke-ArmRequest -ResourceId $resourcePage
                        $ids += @($page.value.id)
                        $resourcePage = $page.nextLink
                    }
                    $removed = $topId -notin $ids
                }
                if (-not $removed) {
                    throw
                }
                $row.Result = 'SKIP'
                $row.Detail = 'ロックの場所が作業中に削除されたため、戻さない'
                $results += $row
                continue
            }
            $matched = $false
            foreach ($attempt in 1..6) {
                $current = Get-WritableBody (Invoke-ArmRequest $lock.Id -ApiVersion $lockApiVersion -Optional) 'Lock'
                if ($current -and (Test-Configuration $current $lock.Body -Exact)) {
                    $matched = $true
                    break
                }
                Start-Sleep -Seconds 10
            }
            if (-not $matched) {
                throw "戻した後の値を確認できません: $($lock.Id)"
            }
            $results += $row
        }
        $resourceId = ''
        if (-not $record.Locks.Count) {
            $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = ''; Kind = 'Lock'; Result = 'OK'; Detail = '戻すロックなし' }
        }
        # すべて戻せたら記録をrestored/へ移す。NGが残れば記録を残し、もう一度Restoreできるようにする。
        if ($ok) {
            $doneDirectory = Join-Path $ownerDirectory 'restored'
            $null = New-Item $doneDirectory -ItemType Directory -Force
            Move-Item $path (Join-Path $doneDirectory "$subscriptionId-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss')).json")
        }
    }
    catch {
        # このサブスクリプションは止め、ほかのサブスクリプションを続ける。
        $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = $resourceId; Kind = ''; Result = 'NG'; Detail = $_.Exception.Message }
    }
}

# ---
# 12. 結果をCSVへ書き出す。NGが一つでもあれば止める。
# ---
$null = New-Item $OutputDirectory -ItemType Directory -Force
$resultPath = Join-Path $OutputDirectory "owner_cleanup_$($Action.ToLowerInvariant())_$environment.csv"
if ($results.Count) {
    $results | Export-Csv $resultPath -Encoding utf8BOM
}
else {
    '"SubscriptionId","Id","Kind","Result","Detail"' | Set-Content $resultPath -Encoding utf8BOM
}
foreach ($result in $results) {
    Write-Host "$($result.Result) $($result.SubscriptionId) $($result.Kind) $(([string]$result.Id).Split('/')[-1]) $($result.Detail)"
}
Write-Host "結果: $resultPath"
if ($results.Result -contains 'NG') {
    throw "NGがあります。$resultPath を確認してください。"
}
