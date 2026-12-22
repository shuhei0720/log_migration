#Requires -Version 7.0
param(
    [Parameter(Mandatory)][ValidateSet('Prepare', 'Check')][string]$Action,
    # 対象を選ぶ。省略すると、targets.csvの全サブスクリプションを扱う。
    [string[]]$SubscriptionIds,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated')
)

# ---
# 準備：移行スクリプトのcommon.ps1から、Azureへの要求処理と、作成先・旧設定を調べる処理（Get-MigrationPlan）を読み込む。
# 案3では、旧設定は利用者が削除するため、基盤側は旧設定に効くロックでは止めない。
# 正本の関数は変えず、このツールの中だけで、ロックを確かめる対象から旧設定・新設定の診断設定と関連付けを外す。
# 作成する保存先・適用除外・DCRに効くロックは、正本と同じく確かめる。
# 作業記録は正本の記録と分け、migration/records/<環境>/prepare/<Sub ID>.jsonに置く。
# ---
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../migration/common.ps1')
$assertMigrationLock = ${function:Assert-NoMigrationLock}
function Assert-NoMigrationLock {
    param([string]$SubscriptionId, [string[]]$ResourceIds)
    $created = @($ResourceIds | Where-Object { $_ -and $_ -notmatch '/providers/Microsoft\.Insights/(diagnosticSettings|dataCollectionRuleAssociations)/' })
    & $assertMigrationLock -SubscriptionId $SubscriptionId -ResourceIds $created
}
$prepareDirectory = Join-Path $recordDirectory 'prepare'
$results = @()
$selectedTargets = @($targets)
if ($PSBoundParameters.ContainsKey('SubscriptionIds')) {
    # 指定したIDが空・重複・targets.csvにない場合は止める。
    if ($SubscriptionIds.Count -eq 0 -or @($SubscriptionIds | Where-Object { $_ -notin $targets.SubscriptionId }).Count -or
        @($SubscriptionIds | Sort-Object -Unique).Count -ne $SubscriptionIds.Count) {
        throw 'targets.csvにあるSub IDを、重複なく指定してください。'
    }
    $selectedTargets = @($targets | Where-Object SubscriptionId -in $SubscriptionIds)
}

foreach ($target in $selectedTargets) {
    $subscriptionId = $target.SubscriptionId
    $resource = $null
    try {
        # ---
        # 1. 前回の記録を読み、同じ環境・移行元・CSVの記録か確かめる。
        # ---
        $recordPath = Join-Path $prepareDirectory "$subscriptionId.json"
        $record = $null
        if (Test-Path $recordPath) {
            $record = Get-Content $recordPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
            if (-not (Test-Configuration $record.Context $migrationContext -Exact) -or -not (Test-Configuration $record.Target $target -Exact) -or
                $record.Destinations -isnot [array] -or $record.NewSettings -isnot [array]) {
                throw "事前準備の記録と環境・CSVが一致しません: $recordPath"
            }
        }

        if ($Action -eq 'Check') {
            # ---
            # 2. 確認：利用者が削除する旧設定（旧ワークスペース宛ての診断設定、旧DCRの関連付け）が残っていればNGにする。
            # 正本と同じく、ハブの旧DCRの関連付け一覧から探す。Azureへは読み取りだけ。
            # ---
            $plan = Get-MigrationPlan -Target $target -OnlyOldSettings
            foreach ($old in $plan.OldSettings) {
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; ResourceId = $old.Id; Kind = $old.Kind; Result = 'NG'; Detail = '旧設定が残っている' }
            }
            if (-not $plan.OldSettings.Count) {
                $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; ResourceId = ''; Kind = ''; Result = 'OK'; Detail = '旧設定なし' }
            }
            continue
        }

        # ---
        # 3. 正本と同じ確認（有効なサブスクリプションか、MFA、移行元、ポリシー割り当て、保存先の地域・名前、作成先のロック）をして、作成先を決める。
        # 診断設定は作らないため、LogDestinationをNoneとして調べ、診断設定の空き枠や名前では止めない。
        # そのため、LAW自身のログを送るためだけの東日本のストレージは作らない。ストレージは旧設定のあるリソースの地域に作る。
        # ---
        # 正本と同じく、Log宛てでも保存用ストレージを作るため、CSVのStorageAccountを必須にする。
        if (-not $record -and $target.LogDestination -eq 'Log' -and -not $target.StorageAccount) {
            throw 'Log宛てでも保存用ストレージを作成します。CSVのStorageAccountに東日本用の名前（jpeを含む）を指定してください。'
        }
        $planTarget = [ordered]@{}
        foreach ($key in $target.Keys) {
            $planTarget[$key] = $target[$key]
        }
        $planTarget.LogDestination = 'None'
        $plan = Get-MigrationPlan -Target $planTarget -Record $record
        $plan.Target = $target
        $plan.Remove('OldSettings')
        $resourceGroupId = "/subscriptions/$subscriptionId/resourceGroups/$($target.ResourceGroup)"

        # ---
        # 4. Azureへ送る設定値を組み立てる。値は正本のstep1_copy.ps1と同じ。
        # 適用除外、除外一覧、保存先（リソースグループ・Log Analytics・ストレージ・テーブル）と、VMがあれば新DCRを作る。
        # 新しい診断設定と関連付けは作らない。
        # ---
        foreach ($assignment in $policyAssignments) {
            $exemptionId = "/subscriptions/$subscriptionId$($assignment.ExemptionPath)"
            $plan.NewSettings += @{
                Id = $exemptionId
                Kind = 'Exemption'
                Body = @{
                    properties = @{
                        policyAssignmentId = $assignment.Id
                        policyDefinitionReferenceIds = @($assignment.ReferenceIds)
                        exemptionCategory = 'Waiver'
                        assignmentScopeValidation = 'Default'
                        expiresOn = $null
                        resourceSelectors = @()
                    }
                }
            }
        }
        # VM Insights修正用Automationの変数ExcludedSubscriptionIdsへ、このSub IDを追加する。共有の変数なので、記録にはSub IDだけを残す。
        $plan.NewSettings += @{ Id = $excludedVariableId; Kind = 'Variable'; Body = $subscriptionId }
        $plan.Destinations += @{
            Id = $resourceGroupId
            Kind = 'Group'
            Body = @{ location = $location }
        }
        $plan.Destinations += @{
            Id = $target.WorkspaceId
            Kind = 'Workspace'
            Body = @{
                location = $location
                properties = @{
                    retentionInDays = 90
                    publicNetworkAccessForIngestion = 'Enabled'
                    publicNetworkAccessForQuery = 'Enabled'
                    features = @{ enableLogAccessUsingOnlyResourcePermissions = $true }
                }
            }
        }
        foreach ($storage in $plan.Discovery.Storages) {
            $storageId = $storage.Id
            $plan.Destinations += @{
                Id = $storageId
                Kind = 'Storage'
                Body = @{
                    location = $storage.Location
                    kind = 'StorageV2'
                    sku = @{ name = $storage.SkuName }
                    properties = @{
                        encryption = @{ requireInfrastructureEncryption = $true }
                        immutableStorageWithVersioning = @{ enabled = $true }
                        publicNetworkAccess = 'Disabled'
                        allowBlobPublicAccess = $false
                        allowSharedKeyAccess = $false
                        supportsHttpsTrafficOnly = $true
                        minimumTlsVersion = 'TLS1_2'
                        networkAcls = @{
                            defaultAction = 'Deny'
                            bypass = 'AzureServices'
                        }
                    }
                }
            }
            $plan.Destinations += @{
                Id = "$storageId/$($storageSettingPaths.Blob)"
                Kind = 'Blob'
                Body = @{ properties = @{ isVersioningEnabled = $true } }
            }
            $plan.Destinations += @{
                Id = "$storageId/$($storageSettingPaths.Lifecycle)"
                Kind = 'Lifecycle'
                Body = @{
                    properties = @{
                        policy = @{
                            rules = @(@{
                                name = 'log-append-1095'
                                enabled = $true
                                type = 'Lifecycle'
                                definition = @{
                                    filters = @{ blobTypes = @('appendBlob') }
                                    actions = @{ baseBlob = @{ delete = @{ daysAfterModificationGreaterThan = 1095 } } }
                                }
                            })
                        }
                    }
                }
            }
            $plan.Destinations += @{
                Id = "$storageId/$($storageSettingPaths.Defender)"
                Kind = 'Defender'
                Body = @{
                    properties = @{
                        isEnabled = $false
                        overrideSubscriptionLevelSettings = $true
                    }
                }
            }
        }
        foreach ($tableName in $plan.Discovery.TableNames) {
            $plan.Destinations += @{
                Id = "$($target.WorkspaceId)/tables/$tableName"
                Kind = 'Table'
                Body = @{
                    properties = @{
                        schema = @{ name = $tableName }
                        totalRetentionInDays = 1095
                    }
                }
            }
        }
        # 旧DCRの関連付けがあるVMがあり、VmLogDestinationがLogなら、新DCRを作る。関連付けは作らない。
        if ($plan.Discovery.Dcr) {
            $plan.NewSettings += @{
                Id = $plan.Discovery.Dcr.Id
                Kind = 'Dcr'
                Body = @{
                    location = $location
                    properties = @{
                        dataSources = @{
                            windowsEventLogs = @(@{
                                name = 'eventLogsDataSource'
                                streams = @('Microsoft-Event')
                                xPathQueries = @(
                                    'Application!*[System[(Level=1 or Level=2 or Level=3 or Level=4 or Level=0 or Level=5)]]'
                                    'Security!*[System[(band(Keywords,13510798882111488))]]'
                                    'System!*[System[(Level=1 or Level=2 or Level=3 or Level=4 or Level=0 or Level=5)]]'
                                )
                            })
                            syslog = @(@{
                                name = 'sysLogsDataSource'
                                streams = @('Microsoft-Syslog')
                                facilityNames = @(
                                    'alert', 'audit', 'auth', 'authpriv', 'clock', 'cron', 'daemon', 'ftp', 'kern'
                                    'local0', 'local1', 'local2', 'local3', 'local4', 'local5', 'local6', 'local7'
                                    'lpr', 'mail', 'news', 'nopri', 'ntp', 'syslog', 'user', 'uucp'
                                )
                                logLevels = @('Debug', 'Info', 'Notice', 'Warning', 'Error', 'Critical', 'Alert', 'Emergency')
                            })
                        }
                        destinations = @{
                            logAnalytics = @(@{
                                name = 'new-workspace'
                                workspaceResourceId = $target.WorkspaceId
                            })
                        }
                        dataFlows = @(
                            @{
                                streams = @('Microsoft-Event')
                                destinations = @('new-workspace')
                            }
                            @{
                                streams = @('Microsoft-Syslog')
                                destinations = @('new-workspace')
                            }
                        )
                    }
                }
            }
        }
        # 作業前からある保存先は、地域だけを確かめ、保持期間やセキュリティ設定を変更しない。
        # 既存Storageの子設定と、既存LAWの作成済みテーブルも変更対象から外す。未作成テーブルは用意する。
        $reusedParents = @($plan.Discovery.ReusedDestinations | Where-Object { $_ -ne $resourceGroupId })
        $plan.Destinations = @(foreach ($destination in $plan.Destinations) {
            if ($destination.Id -in $plan.Discovery.ReusedDestinations) {
                $destination.Reuse = $true
                $destination.Body = @{ location = $destination.Body.location }
            }
            elseif (@($reusedParents | Where-Object { $destination.Id -like "$_/*" }).Count) {
                if ($destination.Kind -ne 'Table' -or (Invoke-ArmRequest -Resource $destination -Optional)) {
                    continue
                }
            }
            $destination
        })
        # 適用除外・除外一覧・新DCRの作業前の値をBeforeへ入れ、戻す場合に使う。再実行では最初の値を使う。
        foreach ($setting in $plan.NewSettings) {
            $saved = @($record.NewSettings | Where-Object Id -eq $setting.Id)
            if ($saved.Count) {
                $setting.Before = $saved[0].Before
            }
            elseif ($setting.Kind -eq 'Variable') {
                $setting.Before = if ($subscriptionId -in (Get-ExcludedIds $setting)) { $subscriptionId }
            }
            else {
                $setting.Before = Get-WritableBody (Invoke-ArmRequest -Resource $setting -Optional) -Kind $setting.Kind
            }
            if ($setting.Before -and $setting.Kind -eq 'Dcr') {
                $body = Get-WritableBody $setting.Before -Kind $setting.Kind
                foreach ($property in $setting.Body.properties.Keys) {
                    $body.properties[$property] = $setting.Body.properties[$property]
                }
                $body.location = $location
                $setting.Body = $body
            }
        }
        $plan.Remove('Discovery')

        # ---
        # 5. 作成する設定値を記録へ保存してから、Azureへ書き込む。前回の記録と値が違えば止め、新しく見つかった設定だけを追記する。
        # 一時ファイルへ書き終えてから置き換え、書込み途中の記録を残さない。
        # ---
        $recordChanged = -not $record
        if ($record) {
            foreach ($collection in @('Destinations', 'NewSettings')) {
                foreach ($planned in $plan.$collection) {
                    $saved = @($record.$collection | Where-Object Id -eq $planned.Id)
                    if (-not $saved.Count) {
                        $record.$collection += @($planned)
                        $recordChanged = $true
                    }
                    elseif (-not (Test-Configuration $planned.Body $saved[0].Body -Exact)) {
                        throw "保存済みの設定値が今回の計画と異なります: $($planned.Id)"
                    }
                }
            }
        }
        else {
            $record = $plan
        }
        if ($recordChanged) {
            $null = New-Item $prepareDirectory -ItemType Directory -Force
            [IO.File]::WriteAllText("$recordPath.tmp", (ConvertTo-Json $record -Depth 40), [Text.Encoding]::UTF8)
            if (Test-Path $recordPath) {
                [IO.File]::Replace("$recordPath.tmp", $recordPath, [NullString]::Value)
            }
            else {
                [IO.File]::Move("$recordPath.tmp", $recordPath)
            }
        }

        # ---
        # 6. 正本のstep1と同じく、適用除外→Automationの除外一覧→保存先・保持期間→DCRの順に設定する。
        # 同じ設定は書き込まず、作成・更新したものは直後にAzureから読み直して確認する。
        # ---
        $providersReady = $false
        $resources = @($record.NewSettings | Where-Object Kind -in 'Exemption', 'Variable')
        $resources += @($record.Destinations)
        $resources += @($record.NewSettings | Where-Object Kind -eq 'Dcr')
        foreach ($resource in $resources) {
            $row = [pscustomobject]@{ SubscriptionId = $subscriptionId; ResourceId = $resource.Id; Kind = $resource.Kind; Result = 'OK'; Detail = '作成・更新した' }
            # 除外一覧の変数にこのSub IDがなければ、配列の末尾へ追加する。
            if ($resource.Kind -eq 'Variable') {
                $ids = @(Get-ExcludedIds $resource)
                $row.Detail = '追加済み'
                if ($subscriptionId -notin $ids) {
                    Set-ExcludedIds $resource ($ids + $subscriptionId)
                    $row.Detail = 'Sub IDを追加した'
                }
                $results += $row
                continue
            }
            # 保存先とDCRに必要なAzureサービスを利用登録し、登録完了（Registered）を待ってから作成へ進む。
            if (-not $providersReady -and $resource.Kind -ne 'Exemption') {
                $namespaces = @('Microsoft.Insights', 'Microsoft.OperationalInsights')
                if (@($record.Destinations | Where-Object Kind -eq 'Storage').Count) {
                    $namespaces += @('Microsoft.Storage', 'Microsoft.Security')
                }
                foreach ($namespace in $namespaces) {
                    $providerId = "/subscriptions/$subscriptionId/providers/$namespace"
                    $provider = Invoke-ArmRequest $providerId -ApiVersion '2021-04-01'
                    if ($provider.registrationState -ne 'Registered') {
                        $null = Invoke-ArmRequest "$providerId/register" -Method Post -ApiVersion '2021-04-01'
                        do {
                            Start-Sleep -Seconds 3
                            $provider = Invoke-ArmRequest $providerId -ApiVersion '2021-04-01'
                        } while ($provider.registrationState -ne 'Registered')
                    }
                }
                $providersReady = $true
            }
            $current = Invoke-ArmRequest -Resource $resource -Optional -Wait
            if ($resource.Reuse) {
                if (-not (Test-Configuration $current $resource.Body -Kind $resource.Kind)) {
                    throw "再利用する保存先がないか、地域が変わっています: $($resource.Id)"
                }
                $row.Detail = '作業前からあるため、設定を変えない'
                $results += $row
                continue
            }
            $currentBody = Get-WritableBody $current -Kind $resource.Kind
            $expected = $resource.Body
            if ($resource.Kind -eq 'Group') {
                $expected = @{}
            }
            $matched = Test-Configuration $current $expected -Kind $resource.Kind
            # 既定値を引き継いでいるだけのテーブルは未設定とみなし、1,095日をテーブルに直接設定する。
            if ($resource.Kind -eq 'Table' -and $current.properties.totalRetentionInDaysAsDefault) {
                $matched = $false
            }
            if ($matched) {
                $row.Detail = '同じ設定のため変更なし'
                $results += $row
                continue
            }
            if ($current -and $resource.Kind -eq 'Exemption') {
                throw '既存の適用除外が指定内容と異なります。'
            }
            # 更新が必要なDCRは、現在値が変更前の記録（Before）と同じ場合だけ書き換える。
            if ($current -and $resource.Kind -eq 'Dcr') {
                if (-not $resource.Before -or -not (Test-Configuration $currentBody $resource.Before -Exact)) {
                    throw "変更予定の設定が記録と異なります: $($resource.Id)"
                }
            }
            $body = ConvertTo-Json $resource.Body -Depth 40 | ConvertFrom-Json -AsHashtable
            $method = 'Put'
            # ストレージの地域・冗長性・暗号化・不変性が記録と違えば、書き換えずに止める。
            # 通信規則は既定拒否とAzureサービスの例外にし、IP・VNetの許可規則は現在の値を残す。
            if ($current -and $resource.Kind -eq 'Storage') {
                $immutable = @{
                    location = $resource.Body.location
                    kind = $resource.Body.kind
                    sku = $resource.Body.sku
                    properties = @{
                        encryption = $resource.Body.properties.encryption
                        immutableStorageWithVersioning = $resource.Body.properties.immutableStorageWithVersioning
                    }
                }
                if (-not (Test-Configuration $current $immutable)) {
                    throw 'Storageの地域・SKU・暗号化・不変性が予定と異なります。'
                }
                $body.properties.networkAcls = $current.properties.networkAcls
                $body.properties.networkAcls.defaultAction = 'Deny'
                $body.properties.networkAcls.bypass = 'AzureServices'
            }
            # Log Analyticsの地域が予定と違えば止める。更新では、他の機能設定を現在値から引き継ぐ。
            if ($current -and $resource.Kind -eq 'Workspace') {
                if (($current.location -replace '\s', '') -ne $location) {
                    throw '既存Log Analyticsの地域が予定と異なります。'
                }
                $method = 'Patch'
                $body.properties.features = $current.properties.features ?? @{}
                $body.properties.features.enableLogAccessUsingOnlyResourcePermissions = $true
            }
            # log-append-1095だけを入れ替え、他の名前のライフサイクルルールは残す。
            if ($resource.Kind -eq 'Lifecycle') {
                $body.properties.policy.rules = @($current.properties.policy.rules | Where-Object {
                    $null -ne $_ -and $_.name -ne 'log-append-1095'
                }) + @($resource.Body.properties.policy.rules)
            }
            # テーブルの列定義を変えないよう、合計保持期間だけを部分更新（PATCH）する。
            if ($current -and $resource.Kind -eq 'Table') {
                $method = 'Patch'
                $body = @{ properties = @{ totalRetentionInDays = 1095 } }
            }
            # DCRがEvent・Syslogの反映前で作成できない場合だけ、10秒待って同じ要求を送る。
            while ($true) {
                try {
                    $null = Invoke-ArmRequest -Resource $resource -Method $method -Body $body
                    break
                }
                catch {
                    $message = $_.Exception.Message + $_.ErrorDetails.Message
                    $outputTables = @([regex]::Matches($message, '(?i)\b(?:output table|table|output stream)\s+\\?[''"](?<table>[^''"\\]+)\\?[''"]') | ForEach-Object { $_.Groups['table'].Value })
                    if ($resource.Kind -ne 'Dcr' -or $message -notmatch 'InvalidOutputTable' -or -not $outputTables -or
                        @($outputTables | Where-Object { $_ -notin @('Event', 'Syslog', 'Microsoft-Event', 'Microsoft-Syslog') }).Count) {
                        throw
                    }
                    Start-Sleep -Seconds 10
                }
            }
            # 作成・更新した設定値をAzureから読み直し、記録の値と比べる。
            $current = Invoke-ArmRequest -Resource $resource -Wait
            if (-not (Test-Configuration $current $expected -Kind $resource.Kind) -or
                ($resource.Kind -eq 'Table' -and $current.properties.totalRetentionInDaysAsDefault)) {
                throw "設定後の確認が一致しません: $($resource.Id)"
            }
            $results += $row
        }
    }
    catch {
        # このサブスクリプションは止め、ほかのサブスクリプションを続ける。
        $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; ResourceId = $resource.Id; Kind = $resource.Kind; Result = 'NG'; Detail = $_.Exception.Message }
    }
}

# ---
# 7. 結果をCSVへ書き出す。NGが一つでもあれば止める。
# ---
$null = New-Item $OutputDirectory -ItemType Directory -Force
$resultPath = Join-Path $OutputDirectory "prepare_owner_$($Action.ToLowerInvariant())_$environment.csv"
if ($results.Count) {
    $results | Export-Csv $resultPath -Encoding utf8BOM
}
else {
    '"SubscriptionId","ResourceId","Kind","Result","Detail"' | Set-Content $resultPath -Encoding utf8BOM
}
foreach ($result in $results) {
    Write-Host "$($result.Result) $($result.SubscriptionId) $($result.Kind) $(([string]$result.ResourceId).Split('/')[-1]) $($result.Detail)"
}
Write-Host "結果: $resultPath"
if ($results.Result -contains 'NG') {
    throw "NGがあります。$resultPath を確認してください。"
}
