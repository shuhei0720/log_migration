#Requires -Version 7.0
param(
    [Parameter(Mandatory)][ValidateSet('Remove', 'Restore', 'Check')][string]$Action,
    # 切り戻すサブスクリプションだけを扱う場合など、対象を選ぶ。省略すると、CSV（Remove）か記録（Restore・Check）の全サブスクリプションを扱う。
    [string[]]$SubscriptionIds,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated')
)

# ---
# 準備：移行スクリプトのcommon.ps1から、Azureへの要求処理、旧設定を集める処理（Get-MigrationPlan）と作業記録の場所を読み込む。
# 外す（Remove）ときだけtargets.csvを読む。戻す（Restore）・確認（Check）は、外したときの記録を読むため、CSVを変えても記録の全サブスクリプションを扱う。
# ロックの記録はmigration/records/<環境>/locks/<Sub ID>.jsonに置く。記録がある間は「外している」状態とし、すべて戻したらrestored/へ移す。
# ---
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../migration/common.ps1') -SkipCsv:($Action -ne 'Remove')
$lockApiVersion = '2020-05-01'
$lockDirectory = Join-Path $recordDirectory 'locks'
$results = @()
$subscriptionIdList = @(if ($Action -eq 'Remove') { $targets.SubscriptionId } else { @(Get-ChildItem $lockDirectory -Filter '*.json' -ErrorAction SilentlyContinue).BaseName })
if ($PSBoundParameters.ContainsKey('SubscriptionIds')) {
    # 指定したIDが空・重複・対象にない場合は止める。誤って別のサブスクリプションのロックを外さないため。
    if ($SubscriptionIds.Count -eq 0 -or @($SubscriptionIds | Where-Object { $_ -notin $subscriptionIdList }).Count -or
        @($SubscriptionIds | Sort-Object -Unique).Count -ne $SubscriptionIds.Count) {
        throw 'Removeはtargets.csv、Restore・Checkはロックの記録にあるSub IDを、重複なく指定してください。'
    }
    $subscriptionIdList = @($subscriptionIdList | Where-Object { $_ -in $SubscriptionIds })
}

foreach ($subscriptionId in $subscriptionIdList) {
    $lockId = ''
    try {
        # ---
        # 1. 前回のロックの記録を読み、同じ環境・サブスクリプションの記録か確かめる。
        # 記録の中に別のサブスクリプションのロックがあれば、そのサブスクリプションは扱わない。
        # ---
        $path = Join-Path $lockDirectory "$subscriptionId.json"
        $record = $null
        if (Test-Path $path) {
            $record = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
            if ($record.Context.Environment -ne $environment -or $record.Context.SubscriptionId -ne $subscriptionId -or $record.Locks -isnot [array]) {
                throw "ロックの記録と環境・サブスクリプションが一致しません: $path"
            }
            foreach ($lock in $record.Locks) {
                if ($lock.Id -notlike "/subscriptions/$subscriptionId/*") {
                    throw "記録のロックIDが対象Sub以外です: $($lock.Id)"
                }
            }
        }
        if ($Action -eq 'Check') {
            # ---
            # 2. 確認：記録が残っているサブスクリプションは、ロックを外したまま（戻し忘れ）としてNGにする。Azureへは書き込まない。
            # ---
            foreach ($lock in $record.Locks) {
                $lockId = $lock.Id
                $current = Get-WritableBody (Invoke-ArmRequest $lock.Id -ApiVersion $lockApiVersion -Optional) 'Lock'
                $detail = '外したまま。Restoreで戻す'
                if ($current -and (Test-Configuration $current $lock.Body -Exact)) {
                    $detail = '戻っているが記録が残っている。Restoreで記録を片付ける'
                }
                elseif ($current) {
                    $detail = '記録と別の値のロックがある。値を確かめて、記録と同じにするか削除してから、Restoreする'
                }
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; LockId = $lock.Id; Level = $lock.Body.properties.level; Result = 'NG'; Detail = $detail }
            }
            continue
        }

        # ---
        # 3. 書き込む前に、移行スクリプトと同じく、サブスクリプションが有効（Enabled）か、トークンにMFAがあるかを確かめる。
        # キャンセル済みのサブスクリプションや、MFAのないログインでは、ロックの削除・作成が拒否されるため、変更前に止める。
        # ---
        $subscriptionState = (Invoke-ArmRequest "/subscriptions/$subscriptionId" -ApiVersion '2022-12-01').state
        if ($subscriptionState -ne 'Enabled') {
            throw "サブスクリプションが有効ではありません（キャンセル済みなど）: $subscriptionState"
        }
        $payload = $script:accessToken.accessToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
        $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload + '=' * ((4 - $payload.Length % 4) % 4))) | ConvertFrom-Json
        if ($claims.idtyp -eq 'user' -and 'mfa' -notin @($claims.amr) -and 'p1' -notin @($claims.acrs)) {
            throw 'Azureへの書き込みに必要なMFAがトークンにありません。MFAを完了してaz loginし直してください。'
        }

        if ($Action -eq 'Remove') {
            # ---
            # 4. 外す：移行で変更する対象のIDを集め、その対象か親に付いた削除ロック・読み取り専用ロックを選ぶ。
            # 対象は、現在の旧設定（Get-MigrationPlan）、移行の作業記録にある旧設定・新設定・保存先と、事前確認がロックを調べる保存先
            # （リソースグループ、Log Analyticsとテーブル、新DCR、地域ごとの名前に変えたストレージ）。
            # 作業記録も使うのは、step3の後の切り戻しでは、旧設定がAzureに残っていないため。
            # 種類を確認できないロックがあれば、このサブスクリプションのロックは1件も外さない。
            # ---
            $target = @($targets | Where-Object SubscriptionId -eq $subscriptionId)[0]
            $plan = Get-MigrationPlan -Target $target -OnlyOldSettings
            $migrationRecord = Read-MigrationRecord -Target $target
            $groupId = "/subscriptions/$subscriptionId/resourceGroups/$($target.ResourceGroup)"
            $targetIds = @(@($plan.OldSettings.Id) + @($migrationRecord.OldSettings.Id) + @($migrationRecord.NewSettings.Id) + @($migrationRecord.Destinations.Id) +
                $groupId + $target.WorkspaceId + "$($target.WorkspaceId)/tables/Event" + "$($target.WorkspaceId)/tables/Syslog" +
                "$groupId/providers/Microsoft.Insights/dataCollectionRules/$($target.WorkspaceName -replace '^log', 'dcr')" |
                Where-Object { $_ -like "/subscriptions/$subscriptionId/*" } | ForEach-Object { [Uri]::UnescapeDataString($_) })
            # ストレージ名は、移行元のリソースの地域でjpeを置き換えるため、jpeの部分を地域の略称に当てはまる形にして照合する。
            $storagePattern = '^$'
            if ($target.StorageAccount) {
                $storagePattern = '^' + [regex]::Escape("$groupId/providers/Microsoft.Storage/storageAccounts/") + [regex]::Escape($target.StorageAccount).Replace('jpe', '[a-z0-9]+') + '(/|$)'
            }
            $locks = @()
            $url = "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.Authorization/locks?api-version=$lockApiVersion"
            while ($url) {
                $page = Invoke-ArmRequest -ResourceId $url
                if ($page.value -isnot [array]) {
                    throw "ロック一覧を取得できません: $url"
                }
                foreach ($lock in $page.value) {
                    $scope = [Uri]::UnescapeDataString(($lock.id -replace '/providers/Microsoft\.Authorization/locks/[^/]+$', ''))
                    if ($lock.properties.level -eq 'NotSpecified' -or ($scope -notmatch $storagePattern -and
                        -not @($targetIds | Where-Object { $_ -eq $scope -or $_.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase) }).Count)) {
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
            # 5. 外す前に、ロックの定義（種類・メモ・所有者）を記録へ書く。一時ファイルへ書き終えてから置き換え、書込み途中の記録を残さない。
            # 記録が残っている（前回外した後に戻していない）場合は、最初に記録した定義を残し、新しく見つかったロックだけを加える。
            # ---
            if (-not $record) {
                $record = @{ Context = @{ Environment = $environment; SubscriptionId = $subscriptionId }; Locks = @() }
            }
            $newLocks = @($locks | Where-Object { $_.id -notin @($record.Locks.Id) })
            if ($newLocks.Count) {
                $record.Locks = @($record.Locks) + @($newLocks | ForEach-Object { @{ Id = $_.id; Body = Get-WritableBody $_ 'Lock' } })
                $null = New-Item $lockDirectory -ItemType Directory -Force
                [IO.File]::WriteAllText("$path.tmp", (ConvertTo-Json $record -Depth 20), [Text.Encoding]::UTF8)
                if (Test-Path $path) {
                    [IO.File]::Replace("$path.tmp", $path, [NullString]::Value)
                }
                else {
                    [IO.File]::Move("$path.tmp", $path)
                }
            }

            # ---
            # 6. ロックを外し、Azureから読み直して無くなったことを確かめる。
            # 外した直後は、読み直しても外す前の内容が返ることがあるため、10秒ずつ待って6回まで読み直す。
            # 記録済みのロックが、作業中に別の値で付け直されていても外す。戻すときは最初に記録した定義を使う。
            # ---
            foreach ($lock in $locks) {
                $lockId = $lock.id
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
                    $operation = '削除'
                    if ($lock.properties.level -eq 'ReadOnly') {
                        $operation = '変更・削除'
                    }
                    $detail += "。サブスクリプション全体のロックのため、戻すまでサブスクリプション内のリソースを$($operation)できる"
                }
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; LockId = $lock.id; Level = $lock.properties.level; Result = 'OK'; Detail = $detail }
            }
            $lockId = ''
            if (-not $locks.Count) {
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; LockId = ''; Level = ''; Result = 'OK'; Detail = '外すロックなし' }
            }
            continue
        }

        # ---
        # 7. 戻す：記録したロックを、記録した定義で作り、Azureから読み直して一致を確かめる。
        # 同じ定義のロックがすでにあれば、戻し済みとして作り直さない。別の値に変わっていれば、上書きせずNGにする。
        # 作れず、ロックの場所（リソース・リソースグループ）が作業中に削除されていた場合は、戻す先がないため飛ばす。
        # 作った直後は、読み直しても作る前の内容が返ることがあるため、10秒ずつ待って6回まで読み直す。
        # ---
        $ok = $true
        foreach ($lock in $record.Locks) {
            $lockId = $lock.Id
            $row = [pscustomobject]@{ SubscriptionId = $subscriptionId; LockId = $lock.Id; Level = $lock.Body.properties.level; Result = 'OK'; Detail = '戻した' }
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
        $lockId = ''
        # すべて戻せたら記録をrestored/へ移し、外していない状態にする。NGが残れば記録を残し、もう一度Restoreできるようにする。
        if ($ok) {
            $doneDirectory = Join-Path $lockDirectory 'restored'
            $null = New-Item $doneDirectory -ItemType Directory -Force
            Move-Item $path (Join-Path $doneDirectory "$subscriptionId-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss')).json")
        }
    }
    catch {
        # このサブスクリプションは止め、ほかのサブスクリプションを続ける。
        $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; LockId = $lockId; Level = ''; Result = 'NG'; Detail = $_.Exception.Message }
    }
}

# ---
# 8. 結果をCSVへ書き出す。NGが一つでもあれば止める。
# ---
$null = New-Item $OutputDirectory -ItemType Directory -Force
$resultPath = Join-Path $OutputDirectory "locks_$($Action.ToLowerInvariant())_$environment.csv"
if ($results.Count) {
    $results | Export-Csv $resultPath -Encoding utf8BOM
}
else {
    '"SubscriptionId","LockId","Level","Result","Detail"' | Set-Content $resultPath -Encoding utf8BOM
}
foreach ($result in $results) {
    Write-Host "$($result.Result) $($result.SubscriptionId) $($result.LockId.Split('/')[-1]) $($result.Detail)"
}
Write-Host "結果: $resultPath"
if ($results.Result -contains 'NG') {
    throw "NGがあります。$resultPath を確認してください。"
}
