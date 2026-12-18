#Requires -Version 7.0
param(
    [string]$Repository = (Join-Path (Split-Path -Parent $PSScriptRoot) 'migration'),
    [string]$ReportPath,
    [switch]$PassThru
)
$ErrorActionPreference = 'Stop'
$sourceFiles = @('common.ps1', 'precheck.ps1', 'step1_copy.ps1', 'step2_verify.ps1', 'step3_delete.ps1', 'step4_final_check.ps1', 'rollback.ps1', 'rollback_check.ps1')
$sourceHashes = @{}
foreach ($name in $sourceFiles) {
    $sourceHashes[$name] = (Get-FileHash (Join-Path $Repository $name) -Algorithm SHA256).Hash
}
$checks = 0
$cases = [Collections.Generic.List[object]]::new()
$startupCases = [Collections.Generic.List[object]]::new()
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('migration-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $scratch
if (-not ('ProceduralReplay.SharedFixture' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
namespace ProceduralReplay {
    public static class SharedFixture {
        public static object State;
        public static readonly object SyncRoot = new object();
    }
    public class Response {
        public int StatusCode;
        public Dictionary<string,string> Headers = new Dictionary<string,string>();
    }
    public class NetworkIOException : System.IO.IOException {
        public string HttpRequestError { get; private set; }
        public NetworkIOException(string error) : base("TEST_NETWORK_FAILURE") { HttpRequestError = error; }
    }
    public class HttpFailure : Exception {
        public Response Response;
        public HttpFailure(int status, string message) : base(message) {
            Response = new Response();
            Response.StatusCode = status;
            Response.Headers["Retry-After"] = "0";
        }
    }
}
'@
}
$global:ProceduralFixture = @{}
[ProceduralReplay.SharedFixture]::State = $global:ProceduralFixture
$mainRunspaceId = [Management.Automation.Runspaces.Runspace]::DefaultRunspace.InstanceId.ToString()
$parallelRunspaceIds = [Collections.Generic.HashSet[string]]::new()
$parallelRequestCount = 0

function Assert-Replay {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "手続型版の検証失敗: $script:activeCase / $Message"
    }
}
function Copy-FixtureValue {
    param($Value)
    ConvertTo-Json -InputObject $Value -Depth 50 | ConvertFrom-Json
}
function Set-FixtureProperty {
    param($Object, [string]$Name, $Value)
    $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}
function Merge-FixtureBody {
    param($Current, $Update)
    $result = Copy-FixtureValue $Current
    if (-not $result) {
        return Copy-FixtureValue $Update
    }
    foreach ($property in $Update.PSObject.Properties) {
        $value = $property.Value
        if ($value -is [pscustomobject] -and $result.($property.Name) -is [pscustomobject]) {
            $value = Merge-FixtureBody $result.($property.Name) $value
        }
        Set-FixtureProperty $result $property.Name $value
    }
    return $result
}
function Get-FixtureIds {
    param([string]$SubscriptionId)
    $group = "/subscriptions/$SubscriptionId/resourceGroups/rg-target"
    [pscustomobject]@{
        Group = $group
        Workspace = "$group/providers/Microsoft.OperationalInsights/workspaces/log-new"
        Dcr = "$group/providers/Microsoft.Insights/dataCollectionRules/dcr-new"
        Storage = "$group/providers/Microsoft.Storage/storageAccounts/stjpe$($SubscriptionId.Substring(0, 4))"
    }
}
function az {
    $global:ProceduralFixture = [ProceduralReplay.SharedFixture]::State
    [Threading.Monitor]::Enter([ProceduralReplay.SharedFixture]::SyncRoot)
    try {
        $arguments = @($args)
        $global:LASTEXITCODE = 0
        if (($arguments[0..1] -join '/') -eq 'account/list') {
            ConvertTo-Json -InputObject @($global:ProceduralFixture.Subscriptions | ForEach-Object {
                @{ id = $_; name = $_ }
            }) -Compress
            return
        }
        if (($arguments[0..1] -join '/') -eq 'account/get-access-token') {
            $subscriptionIndex = [Array]::IndexOf($arguments, '--subscription')
            if ($subscriptionIndex -lt 0 -or $arguments[$subscriptionIndex + 1] -notin $global:ProceduralFixture.Subscriptions) {
                throw 'TEST_WORKER_SUBSCRIPTION_MISSING'
            }
            $global:ProceduralFixture.TokenReads++
            if ($global:ProceduralFixture.FailToken) {
                $global:LASTEXITCODE = 1
                return
            }
            # 本物と同じJWT形式にし、2番目の部分へTokenClaims（既定はMFA済みのユーザー）を入れる。
            $claims = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $global:ProceduralFixture.TokenClaims -Compress))).TrimEnd('=').Replace('+', '-').Replace('/', '_')
            ConvertTo-Json @{ accessToken = "offline.$claims.test-token"; expires_on = 4102444800 } -Compress
            return
        }
        throw "想定外CLI: $($arguments -join ' ')"
    }
    finally {
        [Threading.Monitor]::Exit([ProceduralReplay.SharedFixture]::SyncRoot)
    }
}
function Start-Sleep {
    param([int]$Seconds, [int]$Milliseconds)
    $global:ProceduralFixture = [ProceduralReplay.SharedFixture]::State
    [Threading.Monitor]::Enter([ProceduralReplay.SharedFixture]::SyncRoot)
    try {
        $global:ProceduralFixture.SleepCalls++
        $global:ProceduralFixture.SleepSeconds.Add($Seconds)
        $global:ProceduralFixture.ClockOffset += $global:ProceduralFixture.ClockStep
    }
    finally {
        [Threading.Monitor]::Exit([ProceduralReplay.SharedFixture]::SyncRoot)
    }
}
function Get-Date {
    param([string]$Format)
    $global:ProceduralFixture = [ProceduralReplay.SharedFixture]::State
    [Threading.Monitor]::Enter([ProceduralReplay.SharedFixture]::SyncRoot)
    try {
        $date = [DateTime]::Now.AddSeconds($global:ProceduralFixture.ClockOffset)
        if ($Format) {
            return $date.ToString($Format)
        }
        return $date
    }
    finally {
        [Threading.Monitor]::Exit([ProceduralReplay.SharedFixture]::SyncRoot)
    }
}
function Invoke-RestMethod {
    param($Uri, $Method = 'Get', $Headers, $ContentType, $TimeoutSec, $Body)
    $global:ProceduralFixture = [ProceduralReplay.SharedFixture]::State
    [Threading.Monitor]::Enter([ProceduralReplay.SharedFixture]::SyncRoot)
    try {
        $fixture = $global:ProceduralFixture
        if ([string]$Uri -like 'https://raw.githubusercontent.com/*') {
            $fixture.RegionReads++
            $regions = @(
                [pscustomobject]@{ name = 'japaneast'; shortName = 'jpe' },
                [pscustomobject]@{ name = 'japanwest'; shortName = 'jpw' },
                [pscustomobject]@{ name = 'canadacentral'; shortName = 'cac' },
                [pscustomobject]@{ name = 'westus'; shortName = 'wus' }
            )
            return ,$regions
        }
        $address = [uri]$Uri
        if ($address.Host -ne 'management.azure.com') {
            throw "外部通信を禁止しています: $Uri"
        }
        $path = [uri]::UnescapeDataString($address.AbsolutePath).TrimEnd('/')
        $methodName = ([string]$Method).ToUpperInvariant()
        $fixture.Reads.Add($path)
        $runspaceId = [Management.Automation.Runspaces.Runspace]::DefaultRunspace.InstanceId.ToString()
        if ($runspaceId -ne $fixture.MainRunspaceId) {
            $fixture.WorkerRequestCount++
            $null = $fixture.WorkerRunspaceIds.Add($runspaceId)
        }
        $fixture.Requests.Add([pscustomobject]@{
            Method = $methodName
            Id = $path
            RunspaceId = [Management.Automation.Runspaces.Runspace]::DefaultRunspace.InstanceId.ToString()
            ThreadId = [Threading.Thread]::CurrentThread.ManagedThreadId
            HasBody = ($null -ne $Body)
        })
        $key = "$methodName $path"
        if ($fixture.TransportFailures.ContainsKey($key) -and $fixture.TransportFailures[$key].Remaining -gt 0) {
            $failure = $fixture.TransportFailures[$key]
            $failure.Remaining--
            switch ($failure.Type) {
                Disconnect { throw [System.Net.Http.HttpRequestException]::new('TEST_CONNECTION_LOST', [System.IO.IOException]::new('TEST_SOCKET_ENDED')) }
                BodyEnded { throw [ProceduralReplay.NetworkIOException]::new('ResponseEnded') }
                Dns { throw [ProceduralReplay.NetworkIOException]::new('NameResolutionError') }
                LegacyDns { throw [System.Net.Http.HttpRequestException]::new('TEST_DNS_FAILURE', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
                Timeout { throw [System.Threading.Tasks.TaskCanceledException]::new('TEST_TIMEOUT', [System.TimeoutException]::new('TEST_CONNECTION_TIMEOUT')) }
                OperationTimeout { throw [System.TimeoutException]::new('TEST_BODY_TIMEOUT') }
                Tls { throw [System.Net.Http.HttpRequestException]::new('TEST_TLS', [System.Security.Authentication.AuthenticationException]::new('TEST_CERTIFICATE')) }
                Cancel { throw [System.Threading.Tasks.TaskCanceledException]::new('TEST_USER_CANCEL') }
                CancelSocket { throw [System.Threading.Tasks.TaskCanceledException]::new('TEST_USER_CANCEL', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) }
                OperationCancel { throw [System.OperationCanceledException]::new('TEST_USER_CANCEL') }
                OtherIo { throw [System.IO.IOException]::new('TEST_NOT_NETWORK_IO') }
            }
        }
        if ($fixture.HttpFailures.ContainsKey($key) -and $fixture.HttpFailures[$key].Remaining -gt 0) {
            $failure = $fixture.HttpFailures[$key]
            $failure.Remaining--
            $httpFailure = New-Object ProceduralReplay.HttpFailure $failure.Status, $failure.Code
            if ($failure.RetryAfter) { $httpFailure.Response.Headers['Retry-After'] = [string]$failure.RetryAfter }
            throw $httpFailure
        }
        if ($fixture.Failures.ContainsKey($key) -and $fixture.Failures[$key] -gt 0) {
            $fixture.Failures[$key]--
            throw (New-Object ProceduralReplay.HttpFailure 500, "TEST_FAILURE: $key")
        }
        if ($fixture.UnauthorizedReads -gt 0) {
            $fixture.UnauthorizedReads--
            throw (New-Object ProceduralReplay.HttpFailure 401, 'TEST_EXPIRED_TOKEN')
        }
        if ($methodName -eq 'POST' -and $path -like '*/Microsoft.Storage/checkNameAvailability') {
            $providerPath = $path -replace '/checkNameAvailability$', ''
            if ($fixture.UnregisteredProviders.ContainsKey($providerPath) -and $fixture.UnregisteredProviders[$providerPath] -ne 'Registered') {
                throw (New-Object ProceduralReplay.HttpFailure 404, 'SubscriptionNotFound')
            }
            $payload = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
            $existingNames = @($fixture.Resources.Keys | Where-Object { $_ -match '/Microsoft.Storage/storageAccounts/[^/]+$' } | ForEach-Object { ($_ -split '/')[-1] })
            $available = $payload.name -notin @($fixture.UnavailableNames) + $existingNames
            return [pscustomobject]@{ nameAvailable = $available }
        }
        if ($methodName -eq 'GET') {
            if ($fixture.Pages.ContainsKey([string]$Uri)) {
                return Copy-FixtureValue $fixture.Pages[[string]$Uri]
            }
            if ($path -match '^/subscriptions/([^/]+)$') {
                # サブスクリプションの状態。既定はEnabledで、SubscriptionStatesでキャンセル済みなどにできる。
                return [pscustomobject]@{ id = $path; subscriptionId = $Matches[1]; state = $fixture.SubscriptionStates[$Matches[1]] ?? 'Enabled' }
            }
            if ($path -match '^(/subscriptions/[^/]+)/providers/Microsoft\.Authorization/locks$') {
                $scope = $Matches[1]
                return [pscustomobject]@{ value = @($fixture.Locks | Where-Object { $_.id -like "$scope/*" }) }
            }
            if ($path -match '^/subscriptions/([^/]+)/resources$') {
                $subscription = $Matches[1]
                $inventory = @($fixture.Inventory | Where-Object { $_.id -like "/subscriptions/$subscription/*" })
                return [pscustomobject]@{ value = $inventory }
            }
            if ($path -like '*/Microsoft.Storage/skus') {
                return [pscustomobject]@{ value = @(
                    [pscustomobject]@{ name = 'Standard_ZRS'; kind = 'StorageV2'; locations = @($fixture.ZrsLocations) },
                    [pscustomobject]@{ name = 'Standard_LRS'; kind = 'StorageV2'; locations = @($fixture.LrsLocations) }
                ) }
            }
            if ($path -like '*/dataCollectionRules/*/associations') {
                $ruleId = $path.Substring(0, $path.Length - '/associations'.Length)
                $associations = @(foreach ($id in $fixture.Resources.Keys) {
                    $resource = $fixture.Resources[$id]
                    if ($id -like '*/dataCollectionRuleAssociations/*' -and $resource.properties.dataCollectionRuleId -eq $ruleId) {
                        [pscustomobject]@{ id = $id; properties = @{ dataCollectionRuleId = $ruleId } }
                    }
                })
                return [pscustomobject]@{ value = $associations }
            }
            if ($path -match '^(.+)/providers/Microsoft\.Insights/(diagnosticSettings|dataCollectionRuleAssociations)$' -and $fixture.DeletedResources.Contains($Matches[1])) {
                throw (New-Object ProceduralReplay.HttpFailure 404, "TEST_PARENT_DELETED: $path")
            }
            if ($path -like '*/providers/Microsoft.Insights/dataCollectionRuleAssociations') {
                $parent = $path.Substring(0, $path.Length - '/providers/Microsoft.Insights/dataCollectionRuleAssociations'.Length)
                return [pscustomobject]@{ value = @(foreach ($id in $fixture.Resources.Keys) {
                    if ($id -like "$parent/providers/Microsoft.Insights/dataCollectionRuleAssociations/*") {
                        Copy-FixtureValue $fixture.Resources[$id]
                    }
                }) }
            }
            if ($path -like '*/diagnosticSettings') {
                $parent = $path.Substring(0, $path.Length - '/providers/Microsoft.Insights/diagnosticSettings'.Length)
                $settings = @(foreach ($id in $fixture.Resources.Keys) {
                    if ($id -like "$parent/providers/Microsoft.Insights/diagnosticSettings/*") {
                        Copy-FixtureValue $fixture.Resources[$id]
                    }
                })
                return [pscustomobject]@{ value = $settings }
            }
            if ($path -match '^/subscriptions/[^/]+/providers/(Microsoft\.(Insights|OperationalInsights|Storage|Security))$') {
                $state = 'Registered'
                if ($fixture.UnregisteredProviders.ContainsKey($path)) {
                    $state = $fixture.UnregisteredProviders[$path]
                }
                if ($state -eq 'Registering' -and $fixture.ProviderPendingReads.ContainsKey($path)) {
                    if ($fixture.ProviderPendingReads[$path] -gt 0) { $fixture.ProviderPendingReads[$path]-- }
                    else { $state = 'Registered'; $fixture.UnregisteredProviders[$path] = $state }
                }
                return [pscustomobject]@{ registrationState = $state }
            }
            if ($path -like '*/policyAssignments') {
                return [pscustomobject]@{ value = @($fixture.Assignments | ForEach-Object {
                    [pscustomobject]@{ id = $_.Id; properties = @{ policyDefinitionId = '/providers/Microsoft.Authorization/policySetDefinitions/offline' } }
                }) }
            }
            if ($path -like '*/policyAssignments/*') {
                return [pscustomobject]@{ id = $path; properties = @{ policyDefinitionId = '/providers/Microsoft.Authorization/policySetDefinitions/offline' } }
            }
            if ($path -like '*/policySetDefinitions/*') {
                return [pscustomobject]@{ properties = @{ policyDefinitions = @($fixture.ReferenceIds | ForEach-Object {
                    [pscustomobject]@{ policyDefinitionReferenceId = $_ }
                }) } }
            }
            if ($fixture.Resources.ContainsKey($path)) {
                $value = Copy-FixtureValue $fixture.Resources[$path]
                if ($fixture.PendingReads.ContainsKey($path) -and $fixture.PendingReads[$path] -gt 0) {
                    $fixture.PendingReads[$path]--
                    $pendingState = $fixture.PendingStates[$path] ?? 'Updating'
                    Set-FixtureProperty $value.properties 'provisioningState' $pendingState
                }
                return $value
            }
            throw (New-Object ProceduralReplay.HttpFailure 404, "TEST_NOT_FOUND: $path")
        }
        if ($methodName -notin @('PUT', 'PATCH', 'DELETE', 'POST')) {
            throw "想定外メソッド: $methodName"
        }
        $subscription = ($path -split '/')[2]
        $changedIds = @()
        $recordPath = Join-Path $fixture.Repository "records/dev/$subscription.json"
        # 名前確認のためのStorage登録だけは、事前確認中・記録保存前でも許可する。
        $storageRegistration = $methodName -eq 'POST' -and $path -match '^/subscriptions/[^/]+/providers/Microsoft\.Storage/register$'
        if ($path -like '*/Microsoft.Automation/automationAccounts/*/variables/*') {
            # 管理用Subの共有変数は、追加する各Sub IDの記録に除外一覧の設定が保存済みであることを確かめる。
            $readIds = { param($text) @($text | ConvertFrom-Json | ConvertFrom-Json) }
            $sentValue = ([Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json).properties.value
            $previousIds = @(& $readIds $fixture.Resources[$path].properties.value)
            $sentIds = @(& $readIds $sentValue)
            $changedIds = @(@($sentIds | Where-Object { $_ -notin $previousIds }) + @($previousIds | Where-Object { $_ -notin $sentIds }))
            foreach ($addedId in @($sentIds | Where-Object { $_ -notin $previousIds })) {
                $addedRecord = Join-Path $fixture.Repository "records/dev/$addedId.json"
                if (-not (Test-Path $addedRecord) -or -not @((Get-Content $addedRecord -Raw -Encoding UTF8 | ConvertFrom-Json).NewSettings |
                    Where-Object { $_.Kind -eq 'Variable' -and $_.Id -eq $path }).Count) {
                    $fixture.WriteBeforeBackup = $true
                    throw 'TEST_WRITE_BEFORE_BACKUP'
                }
            }
        }
        elseif (-not (Test-Path $recordPath) -and -not $storageRegistration) {
            $fixture.WriteBeforeBackup = $true
            throw 'TEST_WRITE_BEFORE_BACKUP'
        }
        if (Test-Path $recordPath) {
            $fixture.BackupWitnesses.Add((Get-Content $recordPath -Raw -Encoding UTF8 | ConvertFrom-Json))
        }
        if ($methodName -eq 'DELETE' -and $path -like "*/diagnosticSettings/$($fixture.DiagnosticName)") {
            $activeRecords = @(Get-ChildItem (Join-Path $fixture.Repository 'records/dev') -Filter '*.json' | Where-Object {
                $_.BaseName -eq $subscription -and (-not $fixture.RollbackSubscriptions -or $_.BaseName -in $fixture.RollbackSubscriptions)
            } | ForEach-Object {
                Get-Content $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            })
            $ownedNew = @($activeRecords.NewSettings | Where-Object { $_.Id -eq $path -and $_.Kind -eq 'Diagnostic' })
            foreach ($record in @($activeRecords | Where-Object { $ownedNew.Count -gt 0 -and $_.Target.SubscriptionId -eq $subscription })) {
                foreach ($old in $record.OldSettings) {
                    if (-not $fixture.Resources.ContainsKey($old.Id)) {
                        $fixture.UnsafeNewDelete = $true
                    }
                }
            }
        }
        $payload = $null
        if ($null -ne $Body) {
            $payload = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
        }
        if ($path -like '*/managementPolicies/*' -and $payload -and @($payload.properties.policy.rules | Where-Object { $null -eq $_ }).Count -gt 0) {
            throw (New-Object ProceduralReplay.HttpFailure 400, 'TEST_INVALID_LIFECYCLE_NULL_RULE')
        }
        if ($methodName -eq 'PUT' -and $path -like '*/Microsoft.Insights/dataCollectionRules/*/providers/Microsoft.Insights/diagnosticSettings/*') {
            $dcrParent = $path -replace '/providers/Microsoft.Insights/diagnosticSettings/[^/]+$', ''
            if (-not $fixture.Resources.ContainsKey($dcrParent)) {
                throw (New-Object ProceduralReplay.HttpFailure 404, 'TEST_DCR_PARENT_MISSING')
            }
            if (@($payload.properties.logs | Where-Object categoryGroup -eq 'audit').Count -gt 0) {
                throw (New-Object ProceduralReplay.HttpFailure 400, 'TEST_DCR_AUDIT_NOT_SUPPORTED')
            }
        }
        if ($path -match '^(.+)/providers/Microsoft\.Insights/(diagnosticSettings|dataCollectionRuleAssociations)/[^/]+$' -and $fixture.DeletedResources.Contains($Matches[1])) {
            $fixture.ParentDeletedWrites++
            throw (New-Object ProceduralReplay.HttpFailure 404, "TEST_PARENT_DELETED: $path")
        }
        if ($methodName -eq 'DELETE' -and -not $fixture.Resources.ContainsKey($path)) {
            throw (New-Object ProceduralReplay.HttpFailure 404, "TEST_NOT_FOUND: $path")
        }
        $fixture.Writes.Add([pscustomobject]@{ Method = $methodName; Id = $path; Body = $payload; Changed = $changedIds })
        if ($methodName -eq 'DELETE') {
            if ($path -match '/(storageAccounts|workspaces)/[^/]+$') {
                throw 'TEST_DESTINATION_DELETION'
            }
            $fixture.Resources.Remove($path)
            if ($path -eq $fixture.LoseDeleteResponseId) {
                $fixture.LoseDeleteResponseId = ''
                throw [System.Net.Http.HttpRequestException]::new('TEST_DELETE_RESPONSE_LOST', [System.IO.IOException]::new('TEST_SOCKET_ENDED'))
            }
            return $null
        }
        if ($methodName -eq 'POST' -and $path -like '*/register') {
            $providerPath = $path.Substring(0, $path.Length - '/register'.Length)
            $fixture.UnregisteredProviders[$providerPath] = if ($fixture.ProviderPendingReads.ContainsKey($providerPath)) { 'Registering' } else { 'Registered' }
            return [pscustomobject]@{ registrationState = 'Registered' }
        }
        $current = $fixture.Resources[$path]
        $value = Merge-FixtureBody $current $payload
        if ($methodName -eq 'PUT' -and $path -match '/Microsoft.Insights/(dataCollectionRules|dataCollectionRuleAssociations)/') {
            $value = Copy-FixtureValue $payload
        }
        Set-FixtureProperty $value 'id' $path
        Set-FixtureProperty $value 'name' (($path -split '/')[-1])
        if (-not $value.properties) {
            Set-FixtureProperty $value 'properties' ([pscustomobject]@{})
        }
        if ($path -notlike '*/diagnosticSettings/*' -and $path -notlike '*/Microsoft.Automation/automationAccounts/*/variables/*') {
            Set-FixtureProperty $value.properties 'provisioningState' 'Succeeded'
        }
        if ($path -like '*/tables/*' -and $payload.properties.PSObject.Properties.Name -contains 'totalRetentionInDays') {
            Set-FixtureProperty $value.properties 'totalRetentionInDaysAsDefault' $false
        }
        if ($path -eq $fixture.BadReadbackId) {
            Set-FixtureProperty $value.properties 'retentionInDays' 7
        }
        $fixture.Resources[$path] = $value
        $response = Copy-FixtureValue $value
        if ($fixture.PendingWriteStates.ContainsKey($path)) { Set-FixtureProperty $response.properties 'provisioningState' $fixture.PendingWriteStates[$path] }
        return $response
    }
    finally {
        [Threading.Monitor]::Exit([ProceduralReplay.SharedFixture]::SyncRoot)
    }
}
function Invoke-WebRequest {
    param($Uri, $Method = 'Get', $Headers, $ContentType, $TimeoutSec, $Body, [switch]$SkipHttpErrorCheck, $OperationTimeoutSeconds)
    $global:ProceduralFixture = [ProceduralReplay.SharedFixture]::State
    try {
        $global:ProceduralFixture.OperationTimeoutValues.Add([int]$OperationTimeoutSeconds)
        $value = Invoke-RestMethod -Uri $Uri -Method $Method -Headers $Headers -ContentType $ContentType -TimeoutSec $TimeoutSec -Body $Body
        $key = ([string]$Method).ToUpperInvariant() + ' ' + ([uri]$Uri).AbsolutePath
        if ($key -in $global:ProceduralFixture.InvalidJsonKeys) { return [pscustomobject]@{ StatusCode = 200; Headers = @{}; Content = '{invalid-json' } }
        return [pscustomobject]@{
            StatusCode = 200
            Headers = @{}
            Content = ConvertTo-Json -InputObject $value -Depth 50 -Compress
        }
    }
    catch [ProceduralReplay.HttpFailure] {
        return [pscustomobject]@{
            StatusCode = $_.Exception.Response.StatusCode
            Headers = $_.Exception.Response.Headers
            Content = ConvertTo-Json @{ error = @{ code = $_.Exception.Message; message = $_.Exception.Message } } -Compress
        }
    }
}
function Add-FixtureResource {
    param([string]$Id, $Body)
    $value = Copy-FixtureValue $Body
    Set-FixtureProperty $value 'id' $Id
    Set-FixtureProperty $value 'name' (($Id -split '/')[-1])
    $global:ProceduralFixture.Resources[$Id] = $value
}
function Add-FixtureDiagnostic {
    param([string]$ParentId, [string]$Name = 'old', [string]$Workspace = $global:ProceduralFixture.SourceWorkspace)
    $body = @{
        properties = @{
            workspaceId = $Workspace
            logs = @(@{ category = '日本語ログ'; enabled = $true; retentionPolicy = @{ enabled = $false; days = 0 } })
            metrics = @(@{ category = 'AllMetrics'; enabled = $true; timeGrain = 'PT1M'; retentionPolicy = @{ enabled = $false; days = 0 } })
        }
    }
    Add-FixtureResource "$ParentId/providers/Microsoft.Insights/diagnosticSettings/$Name" $body
}
function Remove-FixtureSource {
    # 移行元のリソースを削除する。Azureと同じく、一覧から消し、付いている診断設定・関連付けも消す。
    param([string]$ParentId)
    $fixture = $global:ProceduralFixture
    $fixture.Inventory = @($fixture.Inventory | Where-Object id -ne $ParentId)
    foreach ($id in @($fixture.Resources.Keys | Where-Object { $_ -like "$ParentId/*" })) {
        $fixture.Resources.Remove($id)
    }
    $null = $fixture.DeletedResources.Add($ParentId)
}
function Write-FixtureCsv {
    param([string]$OmitColumn)
    $rows = @($global:ProceduralFixture.Rows)
    if ($OmitColumn) {
        $rows = @($rows | Select-Object -Property * -ExcludeProperty $OmitColumn)
    }
    $rows | Export-Csv (Join-Path $global:ProceduralFixture.Repository 'targets.csv') -NoTypeInformation -Encoding UTF8
}
function Reset-Fixture {
    param([string]$Diagnostic = 'Storage', [string]$Vm = 'Log', [switch]$NoSources)
    $root = Join-Path $scratch ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory $root
    foreach ($file in $sourceFiles) {
        Copy-Item (Join-Path $Repository $file) (Join-Path $root $file)
    }
    $commonPath = Join-Path $root 'common.ps1'
    $externalMocks = @('Copy-FixtureValue', 'Set-FixtureProperty', 'Merge-FixtureBody', 'az', 'Start-Sleep', 'Get-Date', 'Invoke-RestMethod', 'Invoke-WebRequest')
    $mockDefinitions = foreach ($name in $externalMocks) {
        'function ' + $name + ' {' + (Get-Item ('function:' + $name)).Definition + '}'
    }
    [IO.File]::AppendAllText($commonPath, "`n# External transport replay for tests only.`n" + ($mockDefinitions -join "`n"), [Text.Encoding]::UTF8)
    $global:ProceduralFixture = @{
        Repository = $root
        MainRunspaceId = $script:mainRunspaceId
        WorkerRunspaceIds = [Collections.Generic.HashSet[string]]::new()
        WorkerRequestCount = 0
        Subscriptions = @('11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222')
        Inventory = @()
        Pages = @{}
        Locks = @()
        Resources = @{}
        Rows = @()
        Failures = @{}
        HttpFailures = @{}
        TransportFailures = @{}
        InvalidJsonKeys = @()
        LoseDeleteResponseId = ''
        PendingWriteStates = @{}
        ProviderPendingReads = @{}
        OperationTimeoutValues = [Collections.Concurrent.ConcurrentBag[int]]::new()
        PendingReads = @{}
        PendingStates = @{}
        UnregisteredProviders = @{}
        UnavailableNames = @()
        ZrsLocations = @('japaneast', 'japanwest', 'canadacentral')
        LrsLocations = @('japaneast', 'japanwest', 'canadacentral', 'westus')
        Reads = [Collections.Generic.List[string]]::new()
        Requests = [Collections.Generic.List[object]]::new()
        Writes = [Collections.Generic.List[object]]::new()
        BackupWitnesses = [Collections.Generic.List[object]]::new()
        RegionReads = 0
        TokenReads = 0
        UnauthorizedReads = 0
        FailToken = $false
        TokenClaims = @{ idtyp = 'user'; amr = @('pwd', 'mfa') }
        BadReadbackId = ''
        RollbackSubscriptions = @()
        WriteBeforeBackup = $false
        UnsafeNewDelete = $false
        DeletedResources = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        SubscriptionStates = @{}
        ParentDeletedWrites = 0
        SleepCalls = 0
        SleepSeconds = [Collections.Generic.List[int]]::new()
        ClockOffset = 0
        ClockStep = 0
    }
    [ProceduralReplay.SharedFixture]::State = $global:ProceduralFixture
    $configuration = & {
        . (Join-Path $root 'common.ps1') -SkipCsv
        @{
            SourceWorkspace = $targetWorkspaceId
            DiagnosticName = $newDiagnosticSettingName
            OldDcrIds = @($oldDcrIds)
            ReferenceIds = @($policyReferenceIds)
            Assignments = @($policyAssignments)
            ExcludedVariableId = $excludedVariableId
        }
    }
    # VM Insights修正用Automationの除外一覧。ポータルの文字列型変数と同じく、値は["Sub ID"]のJSON文字列を持つ。
    $global:ProceduralFixture.ExcludedVariableId = $configuration.ExcludedVariableId
    $global:ProceduralFixture.PreexcludedId = '99999999-9999-9999-9999-999999999999'
    Add-FixtureResource $configuration.ExcludedVariableId @{
        properties = @{
            value = ConvertTo-Json -InputObject (ConvertTo-Json -InputObject @($global:ProceduralFixture.PreexcludedId) -Compress) -Compress
            isEncrypted = $false
            description = '修正対象から外すSub'
        }
    }
    # 移行元のLog Analytics。事前確認で存在を確かめる。
    Add-FixtureResource $configuration.SourceWorkspace @{ location = 'japaneast'; properties = @{} }
    $global:ProceduralFixture.SourceWorkspace = $configuration.SourceWorkspace
    $global:ProceduralFixture.DiagnosticName = $configuration.DiagnosticName
    $global:ProceduralFixture.OldDcrIds = $configuration.OldDcrIds
    $global:ProceduralFixture.ReferenceIds = $configuration.ReferenceIds
    $global:ProceduralFixture.Assignments = $configuration.Assignments
    foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
        $ids = Get-FixtureIds $subscription
        $global:ProceduralFixture.Rows += [pscustomobject][ordered]@{
            SubscriptionName = $subscription
            ResourceGroup = 'rg-target'
            StorageAccount = "stjpe$($subscription.Substring(0, 4))"
            WorkspaceName = 'log-new'
            LogDestination = $Diagnostic
            VmLogDestination = $Vm
        }
        if ($NoSources) {
            continue
        }
        $sourceGroup = "/subscriptions/$subscription/resourceGroups/rg-source"
        $resourceId = "$sourceGroup/providers/Microsoft.Test/widgets/source"
        $machineType = 'virtualMachines'
        if ($subscription -eq $global:ProceduralFixture.Subscriptions[1]) {
            $machineType = 'virtualMachineScaleSets'
        }
        $machineId = "$sourceGroup/providers/Microsoft.Compute/$machineType/old-related"
        $global:ProceduralFixture.Inventory += [pscustomobject]@{
            id = $resourceId
            type = 'Microsoft.Test/widgets'
            location = 'japaneast'
        }
        $global:ProceduralFixture.Inventory += [pscustomobject]@{
            id = $machineId
            type = "Microsoft.Compute/$machineType"
            location = 'japaneast'
        }
        Add-FixtureDiagnostic $resourceId
        Add-FixtureDiagnostic $resourceId 'unrelated' '/unrelated-workspace'
        Add-FixtureResource "$machineId/providers/Microsoft.Insights/dataCollectionRuleAssociations/old" @{
            properties = @{
                description = '元の関連付け'
                dataCollectionRuleId = $configuration.OldDcrIds[0]
                dataCollectionEndpointId = '/old-endpoint'
                provisioningState = 'Succeeded'
            }
        }
    }
    $global:ProceduralFixture.OriginalResources = Copy-FixtureValue $global:ProceduralFixture.Resources
    Write-FixtureCsv
}
function Invoke-ReplayStep {
    param([string]$Step, [switch]$ExpectFailure, [string[]]$SubscriptionIds)
    $file = @{
        precheck = 'precheck.ps1'
        copy = 'step1_copy.ps1'
        verify = 'step2_verify.ps1'
        delete = 'step3_delete.ps1'
        rollback = 'rollback.ps1'
        rollbackcheck = 'rollback_check.ps1'
    }[$Step]
    $failed = $false
    $global:ProceduralFixture.RollbackSubscriptions = @()
    if ($Step -eq 'rollback' -and $PSBoundParameters.ContainsKey('SubscriptionIds')) {
        $global:ProceduralFixture.RollbackSubscriptions = @($SubscriptionIds)
    }
    try {
        if ($PSBoundParameters.ContainsKey('SubscriptionIds')) {
            $null = & (Join-Path $global:ProceduralFixture.Repository $file) -SubscriptionIds $SubscriptionIds
        }
        else {
            $null = & (Join-Path $global:ProceduralFixture.Repository $file)
        }
    }
    catch {
        $failed = $true
        $global:ProceduralFixture.LastError = $_
        if (-not $ExpectFailure) {
            throw
        }
    }
    Assert-Replay ($failed -eq [bool]$ExpectFailure) "$Step の成否が期待どおり"
}
function Get-FixtureExcludedIds {
    # 除外一覧の変数を読み、配列の要素と、保存された値をそのまま返す。
    $value = $global:ProceduralFixture.Resources[$global:ProceduralFixture.ExcludedVariableId].properties.value
    [pscustomobject]@{ Ids = @($value | ConvertFrom-Json | ConvertFrom-Json); Raw = $value }
}
function Set-FixtureExcludedValue {
    param([string]$Value)
    $global:ProceduralFixture.Resources[$global:ProceduralFixture.ExcludedVariableId].properties.value = $Value
}
function Get-FixtureSubscriptionWrites {
    # 指定Subのリソースへの書込みに、共有の除外一覧でそのSub IDを足し引きした書込みを加えて返す。
    # Exceptを付けると、指定Sub以外のSubに関わる書込みを返す。
    param([string]$SubscriptionId, [switch]$Except)
    @($global:ProceduralFixture.Writes | Where-Object {
        $write = $_
        if ($write.Id -eq $global:ProceduralFixture.ExcludedVariableId) {
            if ($Except) { @($write.Changed | Where-Object { $_ -ne $SubscriptionId }).Count -gt 0 }
            else { $SubscriptionId -in @($write.Changed) }
        }
        elseif ($Except) { $write.Id -notlike "/subscriptions/$SubscriptionId/*" }
        else { $write.Id -like "/subscriptions/$SubscriptionId/*" }
    })
}
function Test-FixtureSettingExists {
    # 除外一覧は全Subで共有する変数なので、そのSub IDが一覧にあるかで判定する。ほかの設定はリソースの有無で判定する。
    param($Setting)
    if ($Setting.Kind -eq 'Variable') {
        return $Setting.Body -in (Get-FixtureExcludedIds).Ids
    }
    return $global:ProceduralFixture.Resources.ContainsKey($Setting.Id)
}
function Get-FixtureRecords {
    @(Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev') -Filter '*.json' | ForEach-Object {
        Get-Content $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    })
}
function Reset-Observation {
    $global:ProceduralFixture.Reads.Clear()
    $global:ProceduralFixture.Requests.Clear()
    $global:ProceduralFixture.Writes.Clear()
    $global:ProceduralFixture.BackupWitnesses.Clear()
    $global:ProceduralFixture.LastError = $null
}
function Invoke-ReplayCase {
    param([string]$Name, [scriptblock]$Body, [string]$Diagnostic = 'Storage', [string]$Vm = 'Log', [switch]$NoSources)
    $script:activeCase = $Name
    Write-Host ('CASE: ' + $Name)
    Reset-Fixture -Diagnostic $Diagnostic -Vm $Vm -NoSources:$NoSources
    $before = $script:checks
    & $Body
    $script:parallelRequestCount += $global:ProceduralFixture.WorkerRequestCount
    foreach ($runspaceId in $global:ProceduralFixture.WorkerRunspaceIds) {
        $null = $script:parallelRunspaceIds.Add($runspaceId)
    }
    $script:cases.Add([pscustomobject]@{
        Case = $Name
        Result = 'PASS'
        Assertions = $script:checks - $before
    })
}
try {
    # --------------------------------------------------
    # common.ps1の配布漏れを別プロセスで再現し、エラー後に成功扱いで進まないことを確かめる。
    # 起動元は既定のContinueにする。通信コマンドは記録して拒否し、実Azureへ接続させない。
    # --------------------------------------------------
    $startupDriver = Join-Path $scratch 'startup-driver.ps1'
    @'
param([string]$ScriptPath, [string]$NetworkMarker)
$ErrorActionPreference = 'Continue'
function az { Add-Content $NetworkMarker 'az'; throw 'TEST_EXTERNAL_FORBIDDEN' }
function Invoke-RestMethod { Add-Content $NetworkMarker 'Invoke-RestMethod'; throw 'TEST_EXTERNAL_FORBIDDEN' }
function Invoke-WebRequest { Add-Content $NetworkMarker 'Invoke-WebRequest'; throw 'TEST_EXTERNAL_FORBIDDEN' }
& $ScriptPath
Write-Output 'TEST_SCRIPT_CONTINUED'
'@ | Set-Content $startupDriver -Encoding UTF8
    foreach ($entrypoint in @('precheck.ps1', 'step1_copy.ps1', 'step2_verify.ps1', 'step3_delete.ps1', 'step4_final_check.ps1', 'rollback_check.ps1')) {
        Invoke-ReplayCase "共通ファイル欠落: $entrypoint" {
            $caseRoot = Join-Path $scratch ([guid]::NewGuid().ToString('N'))
            $null = New-Item $caseRoot -ItemType Directory
            foreach ($name in $sourceFiles | Where-Object { $_ -ne 'common.ps1' }) {
                Copy-Item (Join-Path $Repository $name) (Join-Path $caseRoot $name)
            }
            $networkMarker = Join-Path $caseRoot 'network-calls.txt'
            $start = [Diagnostics.ProcessStartInfo]::new()
            $start.FileName = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
            $start.UseShellExecute = $false
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            $start.StandardOutputEncoding = [Text.Encoding]::UTF8
            $start.StandardErrorEncoding = [Text.Encoding]::UTF8
            foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $startupDriver, '-ScriptPath', (Join-Path $caseRoot $entrypoint), '-NetworkMarker', $networkMarker)) {
                $start.ArgumentList.Add($argument)
            }
            $process = [Diagnostics.Process]::Start($start)
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit()
            Assert-Replay ($process.ExitCode -eq 1) '共通ファイルの欠落を失敗として終了する'
            Assert-Replay ($stderr.Result.Contains('common.ps1')) '失敗理由は共通ファイルの読込み失敗'
            Assert-Replay ([string]::IsNullOrWhiteSpace($stdout.Result)) '成功表示せず、呼出し後の処理も実行しない'
            Assert-Replay (-not (Test-Path $networkMarker)) '実通信コマンドを呼ばない'
            Assert-Replay (@(Get-ChildItem $caseRoot -Filter '*.csv').Count -eq 0) '成功と誤認する結果CSVを作らない'
            $startupCases.Add([pscustomobject]@{ Script = $entrypoint; ExitCode = $process.ExitCode; ExternalCalls = 0; CallerPreference = 'Continue' })
            $process.Dispose()
        }
    }
    # --------------------------------------------------
    # 診断ログとVMログの作成指定を変え、複製から切り戻しまでの流れを確かめる。
    # --------------------------------------------------
    foreach ($mode in @(
        @{ Name = 'StorageとVM'; Diagnostic = 'Storage'; Vm = 'Log' },
        @{ Name = 'LogとVM'; Diagnostic = 'Log'; Vm = 'Log' },
        @{ Name = 'Storageのみ'; Diagnostic = 'Storage'; Vm = 'None' },
        @{ Name = 'Logのみ'; Diagnostic = 'Log'; Vm = 'None' },
        @{ Name = 'VMのみ'; Diagnostic = 'None'; Vm = 'Log' },
        @{ Name = '診断空欄とVM'; Diagnostic = ''; Vm = 'Log' },
        @{ Name = '両方None'; Diagnostic = 'None'; Vm = 'None' },
        @{ Name = '両方空欄'; Diagnostic = ''; Vm = '' }
    )) {
        Invoke-ReplayCase "$($mode.Name): 全工程・再実行・切戻し" -Diagnostic $mode.Diagnostic -Vm $mode.Vm -Body {
            Invoke-ReplayStep precheck
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'precheckは書込み0'
            Assert-Replay (-not (Test-Path (Join-Path $global:ProceduralFixture.Repository 'records'))) 'precheckは記録を作らない'
            Invoke-ReplayStep copy
            $records = @(Get-FixtureRecords)
            Assert-Replay ($records.Count -eq 2) '2Subの記録を保存'
            foreach ($record in $records) {
                Assert-Replay ($record.OldSettings.Count -eq 2) '省略側も旧診断と旧関連を保存'
                Assert-Replay ('Discovery' -notin $record.PSObject.Properties.Name) '探索用の一時情報を変更前記録へ保存しない'
                Assert-Replay (@($record.Destinations | Where-Object Kind -eq 'Storage').Count -eq 1) '全フラグで指定Storageを準備'
                Assert-Replay (@($record.Destinations | Where-Object Kind -eq 'Workspace').Count -eq 1) '全フラグでLAWを準備'
                Assert-Replay (@($record.Destinations | Where-Object Kind -eq 'Table').Count -eq 2) 'VMを止める場合もEvent/Syslogを準備'
                $storage = @($record.Destinations | Where-Object Kind -eq 'Storage')[0]
                $storageProperties = $global:ProceduralFixture.Resources[$storage.Id].properties
                Assert-Replay ($storageProperties.publicNetworkAccess -eq 'Disabled') '原本どおりStorage公開アクセス無効'
                Assert-Replay ($storageProperties.networkAcls.defaultAction -eq 'Deny' -and $storageProperties.networkAcls.bypass -eq 'AzureServices') '原本どおり既定拒否とAzureServices例外'
                Assert-Replay ($storageProperties.allowBlobPublicAccess -eq $false -and $storageProperties.allowSharedKeyAccess -eq $false) 'Blob匿名公開と共有キーを無効化'
                $workspace = @($record.Destinations | Where-Object Kind -eq 'Workspace')[0]
                $workspaceProperties = $global:ProceduralFixture.Resources[$workspace.Id].properties
                Assert-Replay ($workspaceProperties.publicNetworkAccessForIngestion -eq 'Enabled' -and $workspaceProperties.publicNetworkAccessForQuery -eq 'Enabled') '原本どおりLAWの取込とクエリの公開アクセス有効'
                Assert-Replay ($workspaceProperties.retentionInDays -eq 90) '指定どおりLAW全体を90日保持'
                $exemptions = @($record.NewSettings | Where-Object Kind -eq 'Exemption')
                Assert-Replay ($exemptions.Count -eq 3) '環境別3割り当ての除外を準備'
                for ($index = 0; $index -lt 3; $index++) {
                    $assignment = $global:ProceduralFixture.Assignments[$index]
                    $exemption = @($exemptions | Where-Object { $_.Body.properties.policyAssignmentId -eq $assignment.Id })[0]
                    $sent = @($global:ProceduralFixture.Writes | Where-Object { $_.Id -eq $exemption.Id -and $_.Method -eq 'PUT' })[0].Body.properties
                    if ($index -lt 2) {
                        Assert-Replay ('policyDefinitionReferenceIds' -in $sent.PSObject.Properties.Name -and @($sent.policyDefinitionReferenceIds).Count -eq 0) '最初の2割り当ては空参照IDで全体除外'
                    }
                    else {
                        Assert-Replay (@($sent.policyDefinitionReferenceIds).Count -eq 12 -and (($sent.policyDefinitionReferenceIds | Sort-Object) -join '|') -ceq (($global:ProceduralFixture.ReferenceIds | Sort-Object) -join '|')) '3件目だけ指定12参照IDを除外'
                    }
                }
                $diagnosticCount = @($record.NewSettings | Where-Object Kind -eq 'Diagnostic').Count
                $associationCount = @($record.NewSettings | Where-Object Kind -eq 'Association').Count
                $diagnosticsEnabled = $mode.Diagnostic -in @('Storage', 'Log')
                $expectedDiagnosticCount = if ($diagnosticsEnabled) { 2 + [int]($mode.Vm -eq 'Log') } else { 0 }
                Assert-Replay ($diagnosticCount -eq $expectedDiagnosticCount) '送信有効時は旧診断のコピーとLAW・作成対象DCR自身、None・空欄では0件'
                $selfId = "$($workspace.Id)/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
                $self = @($record.NewSettings | Where-Object Id -eq $selfId)
                $dcrId = (Get-FixtureIds $record.Target.SubscriptionId).Dcr
                $dcrSelfId = "$dcrId/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
                $dcrSelf = @($record.NewSettings | Where-Object Id -eq $dcrSelfId)
                Assert-Replay ($dcrSelf.Count -eq [int]($diagnosticsEnabled -and $mode.Vm -eq 'Log')) '移行先DCR自身の診断は両方の送信フラグに従う'
                if ($dcrSelf.Count) {
                    $properties = $dcrSelf[0].Body.properties
                    Assert-Replay (@($properties.logs).Count -eq 1 -and $properties.logs[0].categoryGroup -eq 'allLogs' -and $properties.logs[0].enabled -eq $true) 'DCR自身はallLogs1件だけを指定し、auditは送らない'
                    Assert-Replay (@($properties.metrics).Count -eq 1 -and $properties.metrics[0].category -eq 'AllMetrics' -and $properties.metrics[0].enabled -eq $false) 'DCR自身のAllMetricsは無効'
                    $destination = if ($mode.Diagnostic -eq 'Storage') { $properties.storageAccountId } else { $properties.workspaceId }
                    Assert-Replay ($destination -eq $(if ($mode.Diagnostic -eq 'Storage') { $storage.Id } else { $workspace.Id })) 'DCR自身もCSVの診断送信先を使う'
                    $dcrWrite = @($global:ProceduralFixture.Writes | Where-Object { $_.Id -eq $dcrId -and $_.Method -eq 'PUT' })[0]
                    $selfWrite = @($global:ProceduralFixture.Writes | Where-Object { $_.Id -eq $dcrSelfId -and $_.Method -eq 'PUT' })[0]
                    Assert-Replay ($global:ProceduralFixture.Writes.IndexOf($dcrWrite) -lt $global:ProceduralFixture.Writes.IndexOf($selfWrite)) 'DCR本体の作成後に自身の診断を作る'
                    $backup = @($global:ProceduralFixture.BackupWitnesses | Where-Object { $_.Target.SubscriptionId -eq $record.Target.SubscriptionId })[0]
                    Assert-Replay (@($backup.NewSettings | Where-Object Id -eq $dcrSelfId).Count -eq 1) '最初の変更前記録にDCR自身の診断も保存する'
                }
                Assert-Replay ($self.Count -eq [int]$diagnosticsEnabled) '新LAW自身も診断ログの送信フラグに従う'
                if ($diagnosticsEnabled) {
                    $properties = $self[0].Body.properties
                    Assert-Replay (@($properties.logs | Where-Object enabled).Count -eq 1 -and $properties.logs[0].categoryGroup -eq 'allLogs' -and $properties.logs[0].enabled -eq $true) '新LAW自身はallLogsだけを有効にする'
                    Assert-Replay (@($properties.metrics | Where-Object enabled).Count -eq 0 -and @($properties.metrics | Where-Object { $_.category -eq 'AllMetrics' -and $_.enabled -eq $false }).Count -eq 1) '新LAW自身のAllMetricsは無効で保存し、メトリックを送信しない'
                    $expectedDestination = if ($mode.Diagnostic -eq 'Storage') { $storage.Id } else { $workspace.Id }
                    $actualDestination = if ($mode.Diagnostic -eq 'Storage') { $properties.storageAccountId } else { $properties.workspaceId }
                    Assert-Replay ($actualDestination -eq $expectedDestination) '新LAW自身もCSVで指定した種類の保存先へ送る'
                    $copy = @($record.NewSettings | Where-Object { $_.Kind -eq 'Diagnostic' -and $_.Id -notin @($selfId, $dcrSelfId) })[0]
                    $oldDiagnostic = @($record.OldSettings | Where-Object Kind -eq 'Diagnostic')[0]
                    Assert-Replay ((ConvertTo-Json $copy.Body.properties.logs -Depth 20 -Compress) -ceq (ConvertTo-Json $oldDiagnostic.Body.properties.logs -Depth 20 -Compress)) '既存リソースのログ設定は旧診断から変えない'
                    Assert-Replay ((ConvertTo-Json $copy.Body.properties.metrics -Depth 20 -Compress) -ceq (ConvertTo-Json $oldDiagnostic.Body.properties.metrics -Depth 20 -Compress)) '既存リソースのメトリック設定は旧診断から変えない'
                }
                Assert-Replay (($associationCount -eq 1) -eq ($mode.Vm -eq 'Log')) '新DCR関連は選択した側だけ'
                foreach ($destination in $record.Destinations) {
                    Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($destination.Id)) '保存先の存在を確認'
                }
                foreach ($old in $record.OldSettings) {
                    Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) 'copyは旧を残す'
                }
            }
            Assert-Replay (-not $global:ProceduralFixture.WriteBeforeBackup) 'すべての変更前に記録がある'
            # 送信先の指定によらず、CSVの全Sub IDをAutomationの除外一覧の末尾へCSV順に追加する。
            $fixture = $global:ProceduralFixture
            $excluded = Get-FixtureExcludedIds
            $expectedIds = @($fixture.PreexcludedId) + @($fixture.Subscriptions)
            Assert-Replay (($excluded.Ids -join ',') -ceq ($expectedIds -join ',')) 'CSVの全Sub IDを除外一覧の末尾へCSV順に追加する'
            Assert-Replay ($excluded.Raw -ceq (ConvertTo-Json -InputObject (ConvertTo-Json -InputObject $expectedIds -Compress) -Compress)) '文字列型の変数に["Sub ID","Sub ID"]の形式で保存する'
            $variableWrites = @($fixture.Writes | Where-Object Id -eq $fixture.ExcludedVariableId)
            Assert-Replay ($variableWrites.Count -eq 2 -and @($variableWrites | Where-Object Method -ne 'PATCH').Count -eq 0) '除外一覧はSubごとにPATCHで1回だけ書き換える'
            for ($index = 0; $index -lt 2; $index++) {
                $sub = $fixture.Subscriptions[$index]
                $position = $fixture.Writes.IndexOf($variableWrites[$index])
                $lastExemption = @($fixture.Writes | Where-Object { $_.Id -like "/subscriptions/$sub/providers/Microsoft.Authorization/policyExemptions/*" })[-1]
                $firstStorage = @($fixture.Writes | Where-Object { $_.Id -like "/subscriptions/$sub/*/Microsoft.Storage/storageAccounts/*" })[0]
                Assert-Replay ($fixture.Writes.IndexOf($lastExemption) -lt $position -and $position -lt $fixture.Writes.IndexOf($firstStorage)) '適用除外の後、保存先を作る前に除外一覧へ追加する'
                $setting = @(@($records | Where-Object { $_.Target.SubscriptionId -eq $sub })[0].NewSettings | Where-Object Kind -eq 'Variable')
                Assert-Replay ($setting.Count -eq 1 -and $setting[0].Id -eq $fixture.ExcludedVariableId -and $setting[0].Body -eq $sub -and $null -eq $setting[0].Before) '記録には変数IDとSub ID、作業前に未登録だったことを残す'
            }
            $hashes = @{}
            foreach ($file in Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev')) {
                $hashes[$file.Name] = (Get-FileHash $file.FullName -Algorithm SHA256).Hash
            }
            Reset-Observation
            Invoke-ReplayStep copy
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '一致済みcopyは書込み0'
            foreach ($file in Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev')) {
                Assert-Replay ($hashes[$file.Name] -eq (Get-FileHash $file.FullName -Algorithm SHA256).Hash) '記録のBeforeを変更しない'
            }
            Invoke-ReplayStep verify
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'verifyは読取りのみ'
            Invoke-ReplayStep delete
            foreach ($old in $records.OldSettings) {
                Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($old.Id)) 'None側も旧設定を削除'
            }
            Reset-Observation
            Invoke-ReplayStep delete
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '削除済みの再実行は変更0'
            Invoke-ReplayStep verify
            Invoke-ReplayStep rollback
            foreach ($old in $records.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '旧設定を復元'
            }
            foreach ($record in $records) {
                foreach ($destination in $record.Destinations) {
                    Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($destination.Id)) '切戻しでも保存先を残す'
                }
                foreach ($setting in $record.NewSettings) {
                    if ($setting.KeepOnRollback) {
                        Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($setting.Id)) '新規DCR本体は残す'
                    }
                    elseif ($setting.Kind -eq 'Variable') {
                        Assert-Replay ($setting.Body -notin (Get-FixtureExcludedIds).Ids) '除外一覧から今回追加したSub IDを外す'
                    }
                    elseif (-not $setting.Before) {
                        Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($setting.Id)) '今回追加した送信設定とWaiverだけ除去'
                    }
                }
            }
            $originalValue = $global:ProceduralFixture.OriginalResources.($global:ProceduralFixture.ExcludedVariableId).properties.value
            Assert-Replay ((Get-FixtureExcludedIds).Raw -ceq $originalValue) '切戻し後の除外一覧は作業前の値と同じ'
            $oldWrites = @($global:ProceduralFixture.Writes | Where-Object { $_.Id -in @($records.OldSettings.Id) })
            $firstNewWrite = @($global:ProceduralFixture.Writes | Where-Object { $_.Id -in @($records.NewSettings.Id) })[0]
            Assert-Replay ($oldWrites.Count -eq @($records.OldSettings).Count -and
                $global:ProceduralFixture.Writes.IndexOf($oldWrites[-1]) -lt $global:ProceduralFixture.Writes.IndexOf($firstNewWrite)) '全Subの旧復元が済んでから最初の新設定取消へ進む'
            Assert-Replay (-not $global:ProceduralFixture.UnsafeNewDelete) '同じSubの旧復元より前に新診断を削除しない'
            Reset-Observation
            Invoke-ReplayStep rollback
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '切戻し再実行は変更0'
            Invoke-ReplayStep rollbackcheck
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '切り戻し後の確認は全件OKで変更0'
        }
    }
    Invoke-ReplayCase 'Storage宛GETのLAW既定方式付加を許容して再実行・削除・復元できる' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        foreach ($setting in @($records.NewSettings | Where-Object Kind -eq 'Diagnostic')) {
            $actual = $global:ProceduralFixture.Resources[$setting.Id]
            Set-FixtureProperty $actual.properties 'logAnalyticsDestinationType' 'AzureDiagnostics'
        }
        Reset-Observation
        Invoke-ReplayStep copy
        Invoke-ReplayStep verify
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'Storage宛の無関係なLAW既定方式だけでは再書込みしない'
        Invoke-ReplayStep delete
        foreach ($old in $records.OldSettings) {
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($old.Id)) 'GETの方式付加があっても旧設定を削除できる'
        }
        Invoke-ReplayStep rollback
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '切り戻しで旧設定を復元する'
        }
    }
    Invoke-ReplayCase 'LAW宛の格納方式変更は許容せず既存設定を保持する' -Diagnostic 'Log' -Body {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $setting = @($records.NewSettings | Where-Object Kind -eq 'Diagnostic')[0]
        $actual = $global:ProceduralFixture.Resources[$setting.Id]
        Set-FixtureProperty $actual.properties 'logAnalyticsDestinationType' 'Dedicated'
        Reset-Observation
        Invoke-ReplayStep copy -ExpectFailure
        Invoke-ReplayStep verify -ExpectFailure
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'LAW宛の方式違いを上書きせず旧設定も削除しない'
        Assert-Replay ($actual.properties.logAnalyticsDestinationType -eq 'Dedicated') '変更された格納方式を保持'
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '方式不一致なら全旧設定を保持'
        }
    }
    Invoke-ReplayCase 'CSV列欠落は空欄と区別して書込み前に停止する' {
        foreach ($column in @('SubscriptionName', 'ResourceGroup', 'StorageAccount', 'WorkspaceName', 'LogDestination', 'VmLogDestination')) {
            Write-FixtureCsv -OmitColumn $column
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.LastError.Exception.Message -match [regex]::Escape($column)) '不足列を理由に停止'
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '列欠落でAzure変更なし'
            Assert-Replay (-not (Test-Path (Join-Path $global:ProceduralFixture.Repository 'records'))) '列欠落で作業記録を作らない'
        }
    }
    Invoke-ReplayCase '対象0件でも東日本StorageとLAWを準備する' -NoSources -Diagnostic 'None' -Vm 'None' -Body {
        Invoke-ReplayStep copy
        foreach ($record in Get-FixtureRecords) {
            Assert-Replay ($record.OldSettings.Count -eq 0) '旧対象は空配列'
            $storage = @($record.Destinations | Where-Object Kind -eq 'Storage')
            Assert-Replay ($storage.Count -eq 1 -and $storage[0].Body.location -eq 'japaneast') '東日本の保存先1つ'
            Assert-Replay (@($record.NewSettings | Where-Object Kind -eq 'Diagnostic').Count -eq 0) '旧対象のない新診断を作らない'
        }
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
    }
    Invoke-ReplayCase '旧DCR関連なしでもEvent・Syslogは1095日保持し、新DCRは作らない' -NoSources -Diagnostic 'None' -Vm 'None' -Body {
        $global:ProceduralFixture.Rows[1].VmLogDestination = ''
        Write-FixtureCsv
        Invoke-ReplayStep copy
        foreach ($record in Get-FixtureRecords) {
            Assert-Replay ($record.OldSettings.Count -eq 0) '旧診断設定と旧DCR関連付けは0件'
            $tables = @($record.Destinations | Where-Object Kind -eq 'Table')
            Assert-Replay ($tables.Count -eq 2) '両Subでテーブルを2つ作成'
            foreach ($tableName in @('Event', 'Syslog')) {
                $tableId = "$($record.Target.WorkspaceId)/tables/$tableName"
                $saved = @($tables | Where-Object Id -eq $tableId)
                $actual = $global:ProceduralFixture.Resources[$tableId]
                Assert-Replay ($saved.Count -eq 1 -and $saved[0].Body.properties.totalRetentionInDays -eq 1095) "$tableName の1095日設定を記録"
                Assert-Replay ($actual.properties.totalRetentionInDays -eq 1095 -and -not $actual.properties.totalRetentionInDaysAsDefault) "$tableName をテーブル単位で1095日に設定"
            }
            Assert-Replay (@($record.NewSettings | Where-Object Kind -in @('Dcr', 'Association')).Count -eq 0) 'None・空欄では新DCRと関連付けを作らない'
        }
        Reset-Observation
        Invoke-ReplayStep copy
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '同じ設定で再実行しても書き直さない'
        Invoke-ReplayStep verify

        # 各テーブルの日数変更をNGにし、複製の再実行で1095日へ戻せることも確認する。
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        foreach ($tableName in @('Event', 'Syslog')) {
            $tableId = "$($ids.Workspace)/tables/$tableName"
            $global:ProceduralFixture.Resources[$tableId].properties.totalRetentionInDays = 365
            Reset-Observation
            Invoke-ReplayStep verify -ExpectFailure
            $results = Import-Csv (Join-Path $global:ProceduralFixture.Repository 'verify_results.csv')
            Assert-Replay (@($results | Where-Object { $_.ResourceId -eq $tableId -and $_.Result -eq 'NG' }).Count -eq 1) "$tableName の日数変更をNGにする"
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '確認中は設定を変更しない'
            Invoke-ReplayStep copy
            Invoke-ReplayStep verify
        }
        # VM送信をLogにしても、旧関連付けがなければDCRは作らず、両テーブルだけを設定する。
        Reset-Fixture -NoSources -Diagnostic 'Log' -Vm 'Log'
        Invoke-ReplayStep copy
        foreach ($record in Get-FixtureRecords) {
            Assert-Replay ($record.OldSettings.Count -eq 0 -and $record.Target.VmLogDestination -eq 'Log') '旧関連付けなしでVM送信Logを指定'
            Assert-Replay (@($record.NewSettings | Where-Object Kind -in @('Dcr', 'Association')).Count -eq 0) '旧関連付けがなければ新DCRと関連付けを作らない'
            Assert-Replay (@($record.Destinations | Where-Object Kind -eq 'Table').Count -eq 2) 'VM送信Logでも両テーブルを設定'
        }
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -match '/Microsoft.Insights/dataCollection(Rules|RuleAssociations)/' }).Count -eq 0) 'DCRと関連付けへの書込み0'
        Assert-Replay (@((Get-FixtureRecords).NewSettings | Where-Object { $_.Kind -eq 'Diagnostic' -and $_.Id -like '*/dataCollectionRules/*' }).Count -eq 0) '旧関連付けがなければ診断LogでもDCR自身の診断は作らない'
        Assert-Replay (@((Get-FixtureRecords).NewSettings | Where-Object Kind -eq 'Diagnostic').Count -eq 2) '旧関連付けがなくても2SubのLAW自身の診断は作る'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase '東日本・西日本・globalの地域別Storageへ送信する' {
        $first = $global:ProceduralFixture.Subscriptions[0]
        foreach ($region in @('japanwest', 'global')) {
            $parent = "/subscriptions/$first/resourceGroups/rg-source/providers/Microsoft.Test/widgets/$region"
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = 'Microsoft.Test/widgets'; location = $region }
            Add-FixtureDiagnostic $parent
        }
        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $first })[0]
        Assert-Replay (@($record.Destinations | Where-Object Kind -eq 'Storage').Count -eq 2) 'globalは東日本と共用'
        foreach ($setting in @($record.NewSettings | Where-Object Kind -eq 'Diagnostic')) {
            if ($setting.Id -like '*/japanwest/*') {
                Assert-Replay ($setting.Body.properties.storageAccountId -like '*/stjpw*') '西日本送信先の略称'
            }
            else {
                Assert-Replay ($setting.Body.properties.storageAccountId -like '*/stjpe*') '東日本またはglobalの送信先'
            }
        }
    }
    Invoke-ReplayCase 'Canadaの旧設定と新LAW自身を地域別Storageへ送り、削除後も確認する' {
        foreach ($item in $global:ProceduralFixture.Inventory) {
            $item.location = 'canadacentral'
        }
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        Reset-Observation
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Assert-Replay (@($global:ProceduralFixture.Reads | Where-Object { $_ -like '*/storageAccounts/stjpe*' }).Count -gt 0) '新LAW自身のための東日本Storageも確認する'
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '削除後再確認は変更0'
        Invoke-ReplayStep rollback
    }
    foreach ($kind in @('StorageV2', 'BlobStorage', 'BlockBlobStorage', 'FileStorage')) {
        Invoke-ReplayCase "Storage kind=$kind の子スコープを探索" -Vm 'None' -Body {
            $subscription = $global:ProceduralFixture.Subscriptions[0]
            $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Storage/storageAccounts/sourceaccount"
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = 'Microsoft.Storage/storageAccounts'; kind = $kind; location = 'japaneast' }
            $services = @('blobServices', 'fileServices', 'queueServices', 'tableServices')
            if ($kind -in @('BlobStorage', 'BlockBlobStorage')) {
                $services = @('blobServices')
            }
            if ($kind -eq 'FileStorage') {
                $services = @('fileServices')
            }
            foreach ($service in $services) {
                Add-FixtureDiagnostic "$parent/$service/default"
            }
            Invoke-ReplayStep copy
            $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
            Assert-Replay (@($record.OldSettings | Where-Object { $_.Id -like "$parent/*" }).Count -eq $services.Count) 'kindに合う子スコープを保存'
            Assert-Replay (@($record.NewSettings | Where-Object { $_.Kind -eq 'Diagnostic' -and $_.Id -like "$parent/*" }).Count -eq $services.Count) '子スコープにも新診断を追加'
        }
    }
    Invoke-ReplayCase '通常一覧にないRedis子DBを親地域のStorageへ移行・復元する' -Vm 'None' -NoSources -Body {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Cache/redisEnterprise/source"
        $database = "$parent/databases/default"
        $global:ProceduralFixture.Inventory += [pscustomobject]@{
            id = $parent
            type = 'Microsoft.Cache/redisEnterprise'
            location = 'canadacentral'
        }
        # 子DBの応答にlocationがない場合でも、親のリージョンで保存先を選べるか試す。
        $global:ProceduralFixture.Pages["https://management.azure.com$parent/databases?api-version=2025-04-01"] = @{
            value = @(@{ id = $database; name = 'default'; type = 'Microsoft.Cache/redisEnterprise/databases'; properties = @{ provisioningState = 'Succeeded' } })
        }
        Add-FixtureDiagnostic $database
        $oldId = "$database/providers/Microsoft.Insights/diagnosticSettings/old"
        $newId = "$database/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"

        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
        $old = @($record.OldSettings | Where-Object Kind -eq 'Diagnostic')
        $new = @($record.NewSettings | Where-Object { $_.Kind -eq 'Diagnostic' -and $_.Id -eq $newId })
        Assert-Replay ($old.Count -eq 1 -and $old[0].Id -eq $oldId) '通常一覧にない実在の子診断を保存'
        Assert-Replay ($new.Count -eq 1 -and $new[0].Id -eq $newId) '子DBへ新診断を追加'
        $storageId = "/subscriptions/$subscription/resourceGroups/rg-target/providers/Microsoft.Storage/storageAccounts/stcac1111"
        Assert-Replay ($new[0].Body.properties.storageAccountId -eq $storageId) 'locationのない子も親のCanada宛て'
        Assert-Replay ($global:ProceduralFixture.Resources[$storageId].location -eq 'canadacentral') '親地域にStorageを作成'
        Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($oldId)) 'copyでは子の旧設定を維持'
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($oldId)) '子の旧設定を削除'
        Invoke-ReplayStep rollback
        Assert-Replay ($global:ProceduralFixture.Resources[$oldId].properties.workspaceId -eq $global:ProceduralFixture.SourceWorkspace) '子の旧送信先を復元'
        Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($newId)) '子の新設定を解除'
    }
    Invoke-ReplayCase 'RedisのDB一覧が空なら存在しない子を調べない' -Vm 'None' -NoSources -Body {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Cache/redisEnterprise/empty"
        $global:ProceduralFixture.Inventory += [pscustomobject]@{
            id = $parent
            type = 'Microsoft.Cache/redisEnterprise'
            location = 'japaneast'
        }
        $global:ProceduralFixture.Pages["https://management.azure.com$parent/databases?api-version=2025-04-01"] = @{ value = @() }
        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
        Assert-Replay ($record.OldSettings.Count -eq 0) '空のDB一覧から旧設定を捏造しない'
        Assert-Replay (@($record.NewSettings | Where-Object Kind -eq 'Diagnostic').Count -eq 1) '旧対象がなくても新LAW自身の診断だけを作る'
        Assert-Replay (@($global:ProceduralFixture.Reads | Where-Object { $_ -like "$parent/databases/*/providers/Microsoft.Insights/diagnosticSettings" }).Count -eq 0) '存在しない子への照会なし'
    }
    Invoke-ReplayCase 'Redis子DBと通常一覧の次ページを両方移行・復元する' -Vm 'None' -NoSources -Body {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Cache/redisEnterprise/paged"
        $archive = "$parent/databases/archive"
        $second = "$parent/databases/second"
        $other = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Network/networkSecurityGroups/next-page"
        $resourcesPage = "https://management.azure.com/subscriptions/$subscription/resources?api-version=2021-04-01"
        $databasesPage = "https://management.azure.com$parent/databases?api-version=2025-04-01"
        $nextResources = $resourcesPage + '&$skiptoken=resources'
        $nextDatabases = $databasesPage + '&$skiptoken=databases'
        $global:ProceduralFixture.Pages[$resourcesPage] = @{
            value = @(@{ id = $parent; type = 'Microsoft.Cache/redisEnterprise'; location = 'canadacentral' })
            nextLink = $nextResources
        }
        $global:ProceduralFixture.Pages[$databasesPage] = @{
            value = @(@{ id = $archive; name = 'archive'; type = 'Microsoft.Cache/redisEnterprise/databases' })
            nextLink = $nextDatabases
        }
        $global:ProceduralFixture.Pages[$nextDatabases] = @{
            value = @(@{ id = $second; name = 'second'; type = 'Microsoft.Cache/redisEnterprise/databases' })
        }
        $global:ProceduralFixture.Pages[$nextResources] = @{
            value = @(@{ id = $other; type = 'Microsoft.Network/networkSecurityGroups'; location = 'japanwest' })
        }
        foreach ($resourceId in @($archive, $second, $other)) {
            Add-FixtureDiagnostic $resourceId
        }
        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
        Assert-Replay (@($record.OldSettings | Where-Object Kind -eq 'Diagnostic').Count -eq 3) 'DB両ページと通常の次ページを保存'
        Assert-Replay (@($record.NewSettings | Where-Object Kind -eq 'Diagnostic').Count -eq 4) '旧3対象と新LAW自身へ新診断を追加'
        foreach ($resourceId in @($archive, $second, $other)) {
            $new = @($record.NewSettings | Where-Object Id -eq "$resourceId/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)")[0]
            $storageName = 'stcac1111'
            if ($resourceId -eq $other) {
                $storageName = 'stjpw1111'
            }
            Assert-Replay ($new.Body.properties.storageAccountId -like "*/storageAccounts/$storageName") 'DBは親の地域、通常資源は自身の地域へ送信'
        }
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        foreach ($resourceId in @($archive, $second, $other)) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey("$resourceId/providers/Microsoft.Insights/diagnosticSettings/old")) '次ページの旧設定も復元'
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey("$resourceId/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)")) '次ページの新設定も解除'
        }
    }
    foreach ($invalid in @(
        @{ Name = '不正診断フラグ'; Field = 'LogDestination'; Value = 'EventHub' },
        @{ Name = '不正VMフラグ'; Field = 'VmLogDestination'; Value = 'Storage' },
        @{ Name = '空RG'; Field = 'ResourceGroup'; Value = '' },
        @{ Name = '空Workspace'; Field = 'WorkspaceName'; Value = '' },
        @{ Name = '不正Storage名'; Field = 'StorageAccount'; Value = 'BAD-NAME' },
        @{ Name = 'jpeが2か所'; Field = 'StorageAccount'; Value = 'jpejpe' },
        @{ Name = 'Storage名25文字'; Field = 'StorageAccount'; Value = ('jpe' + ('a' * 22)) },
        @{ Name = '空Sub'; Field = 'SubscriptionName'; Value = '' }
    )) {
        Invoke-ReplayCase "CSV入力拒否: $($invalid.Name)" {
            $global:ProceduralFixture.Rows[0].($invalid.Field) = $invalid.Value
            Write-FixtureCsv
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '入力異常は変更前に停止'
        }
    }
    Invoke-ReplayCase '作業前からある同地域の保存先は、設定値を変更せず全工程で再利用する' -Vm 'None' -Body {
        $snapshots = @{}
        $global:ProceduralFixture.ZrsLocations = @()
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $ids = Get-FixtureIds $subscription
            Add-FixtureResource $ids.Group @{ location = 'japaneast'; tags = @{ keep = 'existing-group' }; properties = @{} }
            Add-FixtureResource $ids.Workspace @{
                location = 'japaneast'
                properties = @{ retentionInDays = 30; publicNetworkAccessForIngestion = 'Disabled'; publicNetworkAccessForQuery = 'Disabled'; features = @{ enableLogAccessUsingOnlyResourcePermissions = $false } }
            }
            Add-FixtureResource $ids.Storage @{
                location = 'japaneast'; kind = 'StorageV2'; sku = @{ name = 'Standard_LRS' }
                properties = @{ publicNetworkAccess = 'Enabled'; allowSharedKeyAccess = $true; networkAcls = @{ defaultAction = 'Allow' }; encryption = @{ requireInfrastructureEncryption = $false } }
            }
            Add-FixtureResource "$($ids.Storage)/blobServices/default" @{ properties = @{ isVersioningEnabled = $false } }
            Add-FixtureResource "$($ids.Storage)/managementPolicies/default" @{ properties = @{ policy = @{ rules = @(@{ name = 'keep-existing'; enabled = $true; definition = @{ actions = @{ baseBlob = @{ delete = @{ daysAfterModificationGreaterThan = 7 } } } } }) } } }
            Add-FixtureResource "$($ids.Storage)/providers/Microsoft.Security/defenderForStorageSettings/current" @{ properties = @{ isEnabled = $true; overrideSubscriptionLevelSettings = $false } }
            foreach ($tableName in @('Event', 'Syslog')) {
                if ($subscription -eq $global:ProceduralFixture.Subscriptions[1] -and $tableName -eq 'Syslog') {
                    continue
                }
                Add-FixtureResource "$($ids.Workspace)/tables/$tableName" @{ properties = @{ totalRetentionInDays = 30; totalRetentionInDaysAsDefault = $true; retentionInDays = 30; schema = @{ name = $tableName; columns = @(@{ name = 'KeepColumn'; type = 'string' }) } } }
            }
            foreach ($id in @($global:ProceduralFixture.Resources.Keys | Where-Object { $_ -eq $ids.Group -or $_ -eq $ids.Workspace -or $_ -eq $ids.Storage -or $_ -like "$($ids.Storage)/*" -or $_ -like "$($ids.Workspace)/tables/*" })) {
                $snapshots[$id] = ConvertTo-Json $global:ProceduralFixture.Resources[$id] -Depth 30 -Compress
            }
        }
        $global:ProceduralFixture.UnavailableNames = @('stjpe1111', 'stjpe2222')
        Invoke-ReplayStep precheck
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '既存保存先の確認は読取りだけ'
        Invoke-ReplayStep copy
        foreach ($record in @(Get-FixtureRecords)) {
            Assert-Replay (@($record.Destinations | Where-Object Reuse).Count -eq 3) '既存RG・LAW・Storageを再利用として記録する'
            Assert-Replay (@($record.Destinations | Where-Object Kind -in @('Blob', 'Lifecycle', 'Defender')).Count -eq 0) '既存Storageの子設定を更新計画へ入れない'
            $tables = @($record.Destinations | Where-Object Kind -eq 'Table')
            if ($record.Target.SubscriptionId -eq $global:ProceduralFixture.Subscriptions[1]) {
                Assert-Replay ($tables.Count -eq 1 -and $tables[0].Id -like '*/tables/Syslog') '既存LAWでは不足しているSyslogテーブルだけを計画へ入れる'
                Assert-Replay ($global:ProceduralFixture.Resources[$tables[0].Id].properties.totalRetentionInDays -eq 1095) '今回作成したテーブルだけ1095日を設定する'
            }
            else {
                Assert-Replay ($tables.Count -eq 0) '両テーブルが既存なら更新計画へ入れない'
            }
        }
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -in @($snapshots.Keys) }).Count -eq 0) '初回の作業でも既存保存先と子設定へ書き込まない'
        Assert-Replay (@($global:ProceduralFixture.Reads | Where-Object { $_ -like '*/Microsoft.Storage/skus' }).Count -eq 0) '既存Storageには新設用のZRS要件を要求しない'
        Reset-Observation
        Invoke-ReplayStep copy
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '再利用の再実行でも保存先を変更しない'
        $secondRecord = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $global:ProceduralFixture.Subscriptions[1] })[0]
        $createdTable = @($secondRecord.Destinations | Where-Object Kind -eq 'Table')[0]
        $global:ProceduralFixture.Resources[$createdTable.Id].properties.totalRetentionInDays = 365
        Reset-Observation
        Invoke-ReplayStep copy
        Assert-Replay ($global:ProceduralFixture.Resources[$createdTable.Id].properties.totalRetentionInDays -eq 1095) '再利用LAWでも今回新設したテーブルは指定日数へ補修する'
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -eq $createdTable.Id -and $_.Method -eq 'PATCH' }).Count -eq 1) '新設テーブルの補修はPATCHを1回送る'
        $savedTable = @((Get-FixtureRecords).Destinations | Where-Object Id -eq $createdTable.Id)[0]
        Assert-Replay (-not $savedTable.Reuse) '今回新設したテーブルを再実行時に再利用へ変更しない'
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        foreach ($id in $snapshots.Keys) {
            Assert-Replay ($snapshots[$id] -ceq (ConvertTo-Json $global:ProceduralFixture.Resources[$id] -Depth 30 -Compress)) '切り戻し後も既存保存先の全設定値が変わらない'
            Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Id -eq $id).Count -eq 0) '再利用した保存先と子設定に書き込まない'
        }
    }
    Invoke-ReplayCase '別スコープで使われているStorage名は事前停止する' {
        Add-FixtureResource '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-other/providers/Microsoft.Storage/storageAccounts/stjpe1111' @{ location = 'japaneast'; properties = @{} }
        $global:ProceduralFixture.UnavailableNames = @('stjpe1111')
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '名前衝突の変更0'
    }
    Invoke-ReplayCase 'ZRS・LRSの両方が非対応の地域を事前停止する' {
        $global:ProceduralFixture.ZrsLocations = @('canadacentral')
        $global:ProceduralFixture.LrsLocations = @('canadacentral')
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'SKU非対応の変更0'
    }
    Invoke-ReplayCase '初回の同名新診断を再利用しない' {
        $parent = $global:ProceduralFixture.Inventory[0].id
        Add-FixtureDiagnostic $parent $global:ProceduralFixture.DiagnosticName '/unrelated-workspace'
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '診断名衝突の変更0'
    }
    Invoke-ReplayCase '新診断を追加する空き5枠上限を事前停止する' {
        $parent = $global:ProceduralFixture.Inventory[0].id
        foreach ($name in @('keep-2', 'keep-3', 'keep-4')) {
            Add-FixtureDiagnostic $parent $name '/unrelated-workspace'
        }
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '5件満杯の変更0'
    }
    Invoke-ReplayCase '両Noneは同名新診断と5件上限に触れない' -Diagnostic 'None' -Vm 'None' -Body {
        $parent = $global:ProceduralFixture.Inventory[0].id
        foreach ($name in @($global:ProceduralFixture.DiagnosticName, 'keep-2', 'keep-3')) {
            Add-FixtureDiagnostic $parent $name '/unrelated-workspace'
        }
        $before = ConvertTo-Json $global:ProceduralFixture.Resources["$parent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"] -Depth 50
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        $after = ConvertTo-Json $global:ProceduralFixture.Resources["$parent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"] -Depth 50
        Assert-Replay ($before -ceq $after) '無関係の同名設定を完全保持'
    }
    Invoke-ReplayCase '関係のないVM・VMSSには新関連を作らない' {
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/no-old"
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = 'Microsoft.Compute/virtualMachines'; location = 'japaneast' }
        }
        Invoke-ReplayStep copy
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -like '*/no-old/*' }).Count -eq 0) '旧関連なしVMへの書込み0'
    }
    # --------------------------------------------------
    # 保存先を作成・更新しても、既存のIP規則や、今回変更しないテーブル設定が残ることを確かめる。
    # --------------------------------------------------
    Invoke-ReplayCase 'Storage ACL・LAW features・分析保持・他ルールを維持する' {
        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords)[0]
        $storage = @($record.Destinations | Where-Object Kind -eq 'Storage')[0]
        $workspace = @($record.Destinations | Where-Object Kind -eq 'Workspace')[0]
        $lifecycle = @($record.Destinations | Where-Object Kind -eq 'Lifecycle')[0]
        $table = @($record.Destinations | Where-Object Kind -eq 'Table')[0]
        $actualStorage = $global:ProceduralFixture.Resources[$storage.Id]
        Set-FixtureProperty $actualStorage.properties.networkAcls 'ipRules' @([pscustomobject]@{ value = '192.0.2.1'; action = 'Allow' })
        Set-FixtureProperty $actualStorage.properties.networkAcls 'virtualNetworkRules' @([pscustomobject]@{ id = '/existing-subnet'; action = 'Allow' })
        $actualStorage.properties.networkAcls.defaultAction = 'Allow'
        $actualWorkspace = $global:ProceduralFixture.Resources[$workspace.Id]
        Set-FixtureProperty $actualWorkspace.properties.features 'preserveMe' $true
        $actualWorkspace.properties.features.enableLogAccessUsingOnlyResourcePermissions = $false
        $actualTable = $global:ProceduralFixture.Resources[$table.Id]
        Set-FixtureProperty $actualTable.properties 'retentionInDays' 30
        Set-FixtureProperty $actualTable.properties 'plan' 'Analytics'
        Set-FixtureProperty $actualTable.properties.schema 'columns' @([pscustomobject]@{ name = 'KeepColumn'; type = 'string' })
        $actualTable.properties.totalRetentionInDays = 365
        Set-FixtureProperty $actualTable.properties 'totalRetentionInDaysAsDefault' $true
        $actualLifecycle = $global:ProceduralFixture.Resources[$lifecycle.Id]
        $otherRule = Copy-FixtureValue @($actualLifecycle.properties.policy.rules | Where-Object name -eq 'log-append-1095')[0]
        $otherRule.name = 'keep-other-rule'
        $otherRule.definition.actions.baseBlob.delete.daysAfterModificationGreaterThan = 7
        $actualLifecycle.properties.policy.rules = @($otherRule)
        Reset-Observation
        Invoke-ReplayStep copy
        Assert-Replay ($global:ProceduralFixture.Resources[$storage.Id].properties.networkAcls.ipRules[0].value -eq '192.0.2.1') 'IP規則保持'
        Assert-Replay ($global:ProceduralFixture.Resources[$storage.Id].properties.networkAcls.virtualNetworkRules[0].id -eq '/existing-subnet') '既存VNet規則保持'
        Assert-Replay ($global:ProceduralFixture.Resources[$workspace.Id].properties.features.preserveMe) '他のWorkspace feature保持'
        $afterTable = $global:ProceduralFixture.Resources[$table.Id]
        Assert-Replay ($afterTable.properties.retentionInDays -eq 30 -and $afterTable.properties.plan -eq 'Analytics') '分析保持とplan保持'
        Assert-Replay ($afterTable.properties.schema.columns[0].name -eq 'KeepColumn') 'schema保持'
        Assert-Replay ($afterTable.properties.totalRetentionInDays -eq 1095 -and -not $afterTable.properties.totalRetentionInDaysAsDefault) '総保持だけ1095に明示設定'
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -eq $table.Id -and $_.Method -eq 'PATCH' }).Count -eq 1) '既存TableはPATCH'
        $rules = @($global:ProceduralFixture.Resources[$lifecycle.Id].properties.policy.rules)
        Assert-Replay (@($rules | Where-Object name -eq 'keep-other-rule')[0].definition.actions.baseBlob.delete.daysAfterModificationGreaterThan -eq 7) '他名ライフルールの設定値保持'
        Assert-Replay (@($rules | Where-Object name -eq 'log-append-1095').Count -eq 1) '1095管理ルール1つ'
        Assert-Replay (@($rules | Where-Object name -eq 'keep-other-rule').Count -eq 1) '他名ライフルール保持'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase '既存Storageの不変条件が違う場合は上書きしない' {
        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords)[0]
        $storage = @($record.Destinations | Where-Object Kind -eq 'Storage')[0]
        $global:ProceduralFixture.Resources[$storage.Id].sku.name = 'Standard_LRS'
        Reset-Observation
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Id -eq $storage.Id).Count -eq 0) 'SKU不一致を変更しない'
    }
    Invoke-ReplayCase '既存newDCRと関連は切戻しでBeforeへ復元する' {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $ids = Get-FixtureIds $subscription
        Add-FixtureResource $ids.Dcr @{
            location = 'japaneast'
            kind = 'Windows'
            tags = @{ keep = 'before' }
            properties = @{
                description = '元のDCR'
                dataSources = @{ windowsEventLogs = @(@{ name = 'before'; streams = @('Microsoft-Event'); xPathQueries = @('Application!*') }) }
                destinations = @{ logAnalytics = @(@{ name = 'before'; workspaceResourceId = '/old-workspace'; workspaceId = 'readonly-guid' }) }
                dataFlows = @(@{ streams = @('Microsoft-Event'); destinations = @('before') })
                immutableId = 'readonly'
                provisioningState = 'Succeeded'
            }
        }
        $machine = @($global:ProceduralFixture.Inventory | Where-Object { $_.id -like "/subscriptions/$subscription/*/old-related" })[0].id
        $association = "$machine/providers/Microsoft.Insights/dataCollectionRuleAssociations/dcr-new"
        Add-FixtureResource $association @{
            properties = @{ description = '元の新側関連'; dataCollectionRuleId = '/legacy-other-dcr'; dataCollectionEndpointId = '/legacy-dce'; provisioningState = 'Succeeded' }
        }
        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
        $dcrEntry = @($record.NewSettings | Where-Object Kind -eq 'Dcr')[0]
        Assert-Replay ($dcrEntry.Before.properties.description -eq '元のDCR') '元DCRのdescription保存'
        Assert-Replay (-not ($dcrEntry.Before.properties.PSObject.Properties.Name -contains 'immutableId')) '読取専用項目を除いて保存'
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        Assert-Replay ($global:ProceduralFixture.Resources[$ids.Dcr].properties.description -eq '元のDCR') 'DCRの元description復元'
        Assert-Replay ($global:ProceduralFixture.Resources[$ids.Dcr].properties.destinations.logAnalytics[0].workspaceResourceId -eq '/old-workspace') 'DCRの元宛先復元'
        Assert-Replay ($global:ProceduralFixture.Resources[$association].properties.dataCollectionRuleId -eq '/legacy-other-dcr') '元の新側関連を復元'
        Assert-Replay ($global:ProceduralFixture.Resources[$association].properties.dataCollectionEndpointId -eq '/legacy-dce') '元DCEも保持'
    }
    Invoke-ReplayCase '旧設定を外すだけの対象も、直接または親から継承したロックを事前確認する' -Diagnostic 'None' -Vm 'None' -Body {
        $fixture = $global:ProceduralFixture
        $sub = $fixture.Subscriptions[0]
        $scope = "/subscriptions/$sub"
        $group = "$scope/resourceGroups/rg-source"
        $source = "$group/providers/Microsoft.Test/widgets/source"
        $machine = "$group/providers/Microsoft.Compute/virtualMachines/old-related"
        $storage = "$group/providers/Microsoft.Storage/storageAccounts/logsource"
        $fixture.Inventory += [pscustomobject]@{ id = $storage; type = 'Microsoft.Storage/storageAccounts'; location = 'japaneast' }
        Add-FixtureDiagnostic "$storage/blobServices/default"
        Add-FixtureDiagnostic $source '旧 診断'
        $destinations = Get-FixtureIds $sub
        Add-FixtureResource $destinations.Group @{ location = 'japaneast'; properties = @{} }
        foreach ($lock in @(
            @{ Scope = $scope; Level = 'ReadOnly' },
            @{ Scope = $group; Level = 'CanNotDelete' },
            @{ Scope = $machine; Level = 'ReadOnly' },
            @{ Scope = $storage; Level = 'CanNotDelete' },
            @{ Scope = $destinations.Group; Level = 'CanNotDelete' },
            @{ Scope = "$machine/providers/Microsoft.Insights/dataCollectionRuleAssociations/old"; Level = 'CanNotDelete' },
            @{ Scope = "$source/providers/Microsoft.Insights/diagnosticSettings/旧 診断"; Level = 'ReadOnly' }
        )) {
            $lockId = "$($lock.Scope)/providers/Microsoft.Authorization/locks/guard"
            $fixture.Locks = @(@{ id = $lockId.ToUpperInvariant(); properties = @{ level = $lock.Level } })
            Reset-Observation
            Invoke-ReplayStep precheck -ExpectFailure
            $rows = @(Import-Csv (Join-Path $fixture.Repository 'precheck_results.csv'))
            $failed = @($rows | Where-Object Result -eq 'NG')
            Assert-Replay ($failed.Count -eq 1 -and $failed[0].SubscriptionId -eq $sub) 'ロックのあるSubだけNG'
            Assert-Replay ($failed[0].Reason -like "*$($lock.Level)*" -and $failed[0].Reason -like "*$($lock.Scope)*") 'ロック種別と設定場所を示す'
            Assert-Replay (@($fixture.Requests | Where-Object Id -eq "$scope/providers/Microsoft.Authorization/locks").Count -eq 1) 'Sub内のロックは1回の一覧取得で調べる'
        }
    }
    Invoke-ReplayCase '移行先LAWとDCRのロックを、ストレージの利用登録より前にまとめて報告する' {
        $fixture = $global:ProceduralFixture
        $sub = $fixture.Subscriptions[0]
        $ids = Get-FixtureIds $sub
        Add-FixtureResource $ids.Workspace @{ location = 'japaneast'; properties = @{} }
        Add-FixtureResource $ids.Dcr @{ location = 'japaneast'; properties = @{} }
        $tableId = "$($ids.Workspace)/tables/Event"
        Add-FixtureResource $tableId @{ properties = @{ totalRetentionInDays = 90 } }
        $tableLock = "$tableId/providers/Microsoft.Authorization/locks/existing-table"
        $fixture.Locks = @(@{ id = $tableLock; properties = @{ level = 'ReadOnly' } })
        Invoke-ReplayStep precheck
        Reset-Observation
        $fixture.Locks += @(
            @{ id = "$($ids.Workspace)/providers/Microsoft.Authorization/locks/workspace-guard"; properties = @{ level = 'ReadOnly' } },
            @{ id = "$($ids.Dcr)/providers/Microsoft.Authorization/locks/dcr-guard"; properties = @{ level = 'CanNotDelete' } }
        )
        $provider = "/subscriptions/$sub/providers/Microsoft.Storage"
        $fixture.UnregisteredProviders[$provider] = 'NotRegistered'
        Invoke-ReplayStep precheck -ExpectFailure
        $report = Import-Csv (Join-Path $fixture.Repository 'precheck_results.csv') | Where-Object SubscriptionId -eq $sub
        Assert-Replay ($report.Reason -notlike "*$tableLock*") '再利用するLAWの既存Eventテーブルは変更しない'
        foreach ($lock in $fixture.Locks | Where-Object { $_.id -ne $tableLock }) {
            Assert-Replay ($report.Reason -like "*$($lock.id)*") '保存先のロックのIDを報告する'
        }
        Assert-Replay ($fixture.UnregisteredProviders[$provider] -eq 'NotRegistered') 'ロックがあればStorageを利用登録しない'
        Assert-Replay (@($fixture.Requests | Where-Object Id -eq "$provider/checkNameAvailability").Count -eq 0) '名前確認も行わない'
    }
    Invoke-ReplayCase '似た名前や対象外の設定のロックは無視し、事前確認の後に追加されたロックは複製前に検出する' {
        $fixture = $global:ProceduralFixture
        $first, $second = $fixture.Subscriptions
        $source = $fixture.Inventory[0].id
        $lockSuffix = '/providers/Microsoft.Authorization/locks/guard'
        $fixture.Locks = @(
            @{ id = ($source -replace '/source$', '/sour') + $lockSuffix; properties = @{ level = 'ReadOnly' } },
            @{ id = "$source/providers/Microsoft.Insights/diagnosticSettings/unrelated$lockSuffix"; properties = @{ level = 'CanNotDelete' } }
        )
        Invoke-ReplayStep precheck
        $fixture.Locks += @{ id = "$source$lockSuffix"; properties = @{ level = 'CanNotDelete' } }
        Reset-Observation
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay (@(Get-FixtureSubscriptionWrites $first).Count -eq 0) 'ロックのあるSubには書き込まない'
        $reports = @(Import-Csv (Join-Path $fixture.Repository 'copy_failures.csv'))
        Assert-Replay ($reports.Count -eq 1 -and $reports[0].SubscriptionId -eq $first -and $reports[0].Reason -like '*CanNotDelete*') '複製失敗にロックの理由を残す'
        Assert-Replay ($fixture.Resources.ContainsKey((Get-FixtureIds $second).Workspace)) 'ほかのSubは複製を続ける'
        $fixture.Locks = @()
        Invoke-ReplayStep copy
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase 'ロック一覧の次ページを調べ、一覧を取得できない場合も複製を開始しない' {
        $fixture = $global:ProceduralFixture
        $sub = $fixture.Subscriptions[0]
        $path = "/subscriptions/$sub/providers/Microsoft.Authorization/locks"
        $next = "https://management.azure.com${path}?api-version=2016-09-01&%24skiptoken=second"
        $fixture.Pages["https://management.azure.com${path}?api-version=2016-09-01"] = @{ value = @(); nextLink = $next }
        $fixture.Pages[$next] = @{ value = @(@{
            id = "$($fixture.Inventory[0].id)/providers/Microsoft.Authorization/locks/late"
            properties = @{ level = 'ReadOnly' }
        }) }
        Invoke-ReplayStep precheck -ExpectFailure
        $rows = @(Import-Csv (Join-Path $fixture.Repository 'precheck_results.csv'))
        Assert-Replay (@($rows | Where-Object { $_.SubscriptionId -eq $sub -and $_.Reason -like '*ReadOnly*' }).Count -eq 1) '2ページ目のロックを検出する'
        $fixture.Pages[$next] = @{}
        Invoke-ReplayStep precheck -ExpectFailure
        $rows = @(Import-Csv (Join-Path $fixture.Repository 'precheck_results.csv'))
        Assert-Replay (@($rows | Where-Object { $_.SubscriptionId -eq $sub -and $_.Reason -like '*ロック一覧*' }).Count -eq 1) '応答にvalueがない場合もNG'
        $fixture.Pages.Clear()
        $fixture.HttpFailures["GET $path"] = @{ Status = 403; Code = 'TEST_LOCK_LIST_DENIED'; Remaining = 1 }
        Invoke-ReplayStep copy -ExpectFailure
        $report = @(Import-Csv (Join-Path $fixture.Repository 'copy_failures.csv'))
        Assert-Replay ($report.Count -eq 1 -and $report[0].Reason -like '*TEST_LOCK_LIST_DENIED*') '取得失敗をロックなしと区別する'
        Assert-Replay (@(Get-FixtureSubscriptionWrites $sub).Count -eq 0) 'ロックを確認できないSubには書き込まない'
    }
    Invoke-ReplayCase 'キャンセル済みなど有効でないSubは、事前確認でそのSubだけNGにする' {
        $fixture = $global:ProceduralFixture
        $first, $second = $fixture.Subscriptions
        foreach ($state in @('Disabled', 'Warned', 'PastDue', 'Deleted')) {
            $fixture.SubscriptionStates[$second] = $state
            Invoke-ReplayStep precheck -ExpectFailure
            $rows = @(Import-Csv (Join-Path $fixture.Repository 'precheck_results.csv'))
            Assert-Replay (@($rows | Where-Object { $_.SubscriptionId -eq $first -and $_.Result -eq 'OK' }).Count -eq 1) "$state / 有効なSubはOKのまま"
            Assert-Replay (@($rows | Where-Object { $_.SubscriptionId -eq $second -and $_.Result -eq 'NG' -and $_.Reason -like "*有効ではありません*: $state" }).Count -eq 1) "$state / 状態を理由にNG"
        }
        $fixture.SubscriptionStates.Clear()
        $fixture.HttpFailures["GET /subscriptions/$second"] = @{ Status = 404; Code = 'SubscriptionNotFound'; Remaining = 1 }
        Invoke-ReplayStep precheck -ExpectFailure
        $rows = @(Import-Csv (Join-Path $fixture.Repository 'precheck_results.csv'))
        Assert-Replay (@($rows | Where-Object { $_.SubscriptionId -eq $second -and $_.Result -eq 'NG' -and $_.Reason -like '*SubscriptionNotFound*' }).Count -eq 1) '状態を取得できない削除済みSubもNG'
        Assert-Replay ($fixture.Writes.Count -eq 0) '事前確認では変更0'
    }
    Invoke-ReplayCase 'キャンセル済みSubはstep1でも書き込む前に止め、ほかのSubは移行を続ける' {
        $fixture = $global:ProceduralFixture
        $first, $second = $fixture.Subscriptions
        Invoke-ReplayStep precheck
        $fixture.SubscriptionStates[$first] = 'Disabled'
        Reset-Observation
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay (@(Get-FixtureSubscriptionWrites $first).Count -eq 0) 'キャンセル済みSubへの書込みと除外一覧への追加0'
        Assert-Replay (-not (Test-Path (Join-Path $fixture.Repository "records/dev/$first.json"))) 'キャンセル済みSubの作業記録を作らない'
        $reports = @(Import-Csv (Join-Path $fixture.Repository 'copy_failures.csv'))
        Assert-Replay ($reports.Count -eq 1 -and $reports[0].SubscriptionId -eq $first -and $reports[0].Reason -like '*: Disabled') '複製失敗に状態を残す'
        Assert-Replay ($fixture.Resources.ContainsKey((Get-FixtureIds $second).Workspace) -and $second -in (Get-FixtureExcludedIds).Ids) 'ほかのSubは複製を続ける'
    }
    foreach ($missing in @(
        @{ Name = '移行元LAW'; Key = 'SourceWorkspace'; Reason = '*移行元のLog Analyticsが見つかりません。targetWorkspaceId*' }
        @{ Name = 'Automationの除外一覧の変数'; Key = 'ExcludedVariableId'; Reason = '*Automationの除外一覧の変数が見つかりません。AutomationAccountId*' }
    )) {
        Invoke-ReplayCase "$($missing.Name)の設定誤りは、事前確認とstep1の変更前に全Subで止める" {
            $fixture = $global:ProceduralFixture
            $fixture.Resources.Remove($fixture[$missing.Key])
            Invoke-ReplayStep precheck -ExpectFailure
            $rows = @(Import-Csv (Join-Path $fixture.Repository 'precheck_results.csv'))
            Assert-Replay ($rows.Count -eq 2 -and @($rows | Where-Object { $_.Result -eq 'NG' -and $_.Reason -like $missing.Reason }).Count -eq 2) '全SubをNGにし、確認する設定名を理由に残す'
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay ($fixture.Writes.Count -eq 0) 'step1でもAzureを変更しない'
            Assert-Replay (@(Get-ChildItem (Join-Path $fixture.Repository 'records/dev') -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0) '作業記録を作らない'
        }
    }
    Invoke-ReplayCase 'MFAのないユーザートークンは、事前確認とstep1の変更前に全Subで止める' {
        $fixture = $global:ProceduralFixture
        $fixture.TokenClaims = @{ idtyp = 'user'; amr = @('pwd') }
        Invoke-ReplayStep precheck -ExpectFailure
        $rows = @(Import-Csv (Join-Path $fixture.Repository 'precheck_results.csv'))
        Assert-Replay ($rows.Count -eq 2 -and @($rows | Where-Object { $_.Result -eq 'NG' -and $_.Reason -like '*MFAがトークンにありません*' }).Count -eq 2) '全SubをMFAの理由でNGにする'
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay ($fixture.Writes.Count -eq 0) 'step1でもAzureを変更しない'
        Assert-Replay (@(Get-ChildItem (Join-Path $fixture.Repository 'records/dev') -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0) '作業記録を作らない'
    }
    Invoke-ReplayCase 'MFA必須化の条件を満たすトークンとサービスプリンシパルは、MFAの確認を通す' {
        $fixture = $global:ProceduralFixture
        foreach ($claims in @(
            @{ idtyp = 'user'; amr = @('pwd', 'mfa') }
            @{ idtyp = 'user'; amr = @('pwd'); acrs = @('p1') }
            @{ idtyp = 'app' }
        )) {
            $fixture.TokenClaims = $claims
            Invoke-ReplayStep precheck
        }
        Assert-Replay ($fixture.Writes.Count -eq 0) '事前確認では変更0'
    }
    Invoke-ReplayCase 'step2以降と切り戻しはSubの状態を読まず、従来どおり動く' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        foreach ($subscription in $fixture.Subscriptions) {
            $fixture.SubscriptionStates[$subscription] = 'Disabled'
        }
        Reset-Observation
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        Invoke-ReplayStep rollbackcheck
        Assert-Replay (@($fixture.Requests | Where-Object { $_.Id -match '^/subscriptions/[^/]+$' }).Count -eq 0) 'step2・step3・切り戻し・切り戻し後の確認で状態を読まない'
    }
    Invoke-ReplayCase 'step2の確認後に追加した削除ロックをstep3の削除前に検出する' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        Invoke-ReplayStep verify
        $source = $fixture.Inventory[0].id
        $fixture.Locks = @(@{ id = "$source/providers/Microsoft.Authorization/locks/guard"; properties = @{ level = 'CanNotDelete' } })
        Reset-Observation
        Invoke-ReplayStep verify
        Assert-Replay (@($fixture.Requests | Where-Object Id -like '*/providers/Microsoft.Authorization/locks').Count -eq 0) '変更しないstep2はロックを調べない'
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay (@($fixture.Requests | Where-Object Method -eq 'DELETE').Count -eq 0) '削除前確認NGなら全Subで削除0件'
        $locks = $fixture.Locks
        $fixture.Locks = @()
        Invoke-ReplayStep delete
        $fixture.Locks = $locks
        Reset-Observation
        Invoke-ReplayStep delete
        & (Join-Path $fixture.Repository 'step4_final_check.ps1')
        Assert-Replay ($fixture.Writes.Count -eq 0) '完了済みの削除とstep4はロックがあっても書込み0件で完了する'
    }
    Invoke-ReplayCase '切り戻しはロックのあるSubを変更前に止め、解除後は未完了のSubだけを戻す' {
        $fixture = $global:ProceduralFixture
        $first, $second = $fixture.Subscriptions
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        $source = $fixture.Inventory[0].id
        $fixture.Locks = @(@{ id = "$source/providers/Microsoft.Authorization/locks/guard"; properties = @{ level = 'ReadOnly' } })
        Reset-Observation
        Invoke-ReplayStep rollback -ExpectFailure
        $report = @(Import-Csv (Join-Path $fixture.Repository 'rollback_failures.csv'))
        Assert-Replay ($report.Count -eq 1 -and $report[0].SubscriptionId -eq $first -and $report[0].Reason -like '*ReadOnly*') 'ロックしたSubが切り戻し失敗の対象になる'
        Assert-Replay (@(Get-FixtureSubscriptionWrites $first).Count -eq 0) 'ロックしたSubは旧設定の復元も始めない'
        Assert-Replay (@(Get-FixtureSubscriptionWrites $second).Count -gt 0) '他Subの切り戻しを続ける'
        $locks = $fixture.Locks
        $fixture.Locks = @()
        Invoke-ReplayStep rollback
        $fixture.Locks = $locks
        Reset-Observation
        Invoke-ReplayStep rollback
        Assert-Replay ($fixture.Writes.Count -eq 0) '切り戻し済みの対象にロックがあっても未完了にはしない'
    }
    Invoke-ReplayCase 'copy途中失敗から未完了だけを再開する' {
        $firstParent = $global:ProceduralFixture.Inventory[0].id
        $id = "$firstParent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
        $global:ProceduralFixture.Failures["PUT $id"] = 4
        Invoke-ReplayStep copy -ExpectFailure
        $hashes = @{}
        foreach ($file in Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev')) {
            $hashes[$file.Name] = (Get-FileHash $file.FullName -Algorithm SHA256).Hash
        }
        $records = @(Get-FixtureRecords)
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) 'copy失敗中は旧を保持'
        }
        Reset-Observation
        Invoke-ReplayStep copy
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Method -eq 'PUT').Count -eq 1) '不足した新診断だけPUT'
        foreach ($file in Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev')) {
            Assert-Replay ($hashes[$file.Name] -eq (Get-FileHash $file.FullName -Algorithm SHA256).Hash) '再開でもBefore固定'
        }
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase '記録保存に失敗したSubはAzure変更を始めない' {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $directory = Join-Path $global:ProceduralFixture.Repository 'records/dev'
        $null = New-Item -ItemType Directory $directory -Force
        $null = New-Item -ItemType Directory (Join-Path $directory "$subscription.json.tmp")
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay (@(Get-FixtureSubscriptionWrites $subscription).Count -eq 0) '保存失敗Subの変更0'
    }
    foreach ($step in @('copy', 'verify', 'delete')) {
        Invoke-ReplayCase "作業途中CSV選択変更を拒否: $step" {
            Invoke-ReplayStep copy
            $hashes = @{}
            foreach ($file in Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev')) {
                $hashes[$file.Name] = (Get-FileHash $file.FullName -Algorithm SHA256).Hash
            }
            $global:ProceduralFixture.Rows[1].VmLogDestination = 'None'
            Write-FixtureCsv
            Reset-Observation
            Invoke-ReplayStep $step -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '選択変更後の変更0'
            foreach ($file in Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev')) {
                Assert-Replay ($hashes[$file.Name] -eq (Get-FileHash $file.FullName -Algorithm SHA256).Hash) '記録の不変'
            }
        }
    }
    Invoke-ReplayCase '後続Subの未完了は全Subの旧DELETEを止める' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $second = $global:ProceduralFixture.Subscriptions[1]
        $record = @($records | Where-Object { $_.Target.SubscriptionId -eq $second })[0]
        $missing = @($record.NewSettings | Where-Object Kind -eq 'Diagnostic')[0]
        $global:ProceduralFixture.Resources.Remove($missing.Id)
        $failurePath = Join-Path $global:ProceduralFixture.Repository 'delete_failures.csv'
        [pscustomobject]@{ SubscriptionId = $second; ResourceId = '/previous-failure'; Reason = 'previous'; Expected = '{}' } | Export-Csv $failurePath
        $failureHash = (Get-FileHash $failurePath).Hash
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '最初のDELETEも実行しない'
        Assert-Replay ((Get-FileHash $failurePath).Hash -eq $failureHash) '全件確認NGでは前回の削除失敗CSVを変更しない'
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '全Subの旧を保持'
        }
    }
    Invoke-ReplayCase '旧削除の途中失敗は失敗Subの後続だけを止め再実行できる' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $firstOld = @($records.OldSettings | Where-Object Kind -eq 'Association')[0]
        $csvHash = (Get-FileHash (Join-Path $global:ProceduralFixture.Repository 'targets.csv')).Hash
        $recordHashes = @{}
        foreach ($file in Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev')) {
            $recordHashes[$file.Name] = (Get-FileHash $file.FullName).Hash
        }
        $global:ProceduralFixture.Failures["DELETE $($firstOld.Id)"] = 4
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        $failedSub = ($firstOld.Id -split '/')[2]
        foreach ($record in $records) {
            foreach ($old in $record.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id) -eq ($record.Target.SubscriptionId -eq $failedSub)) '失敗Subの旧設定は残し、ほかのSubは削除する'
            }
        }
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Method -eq 'DELETE').Count -eq 2) '正常Subの関連と診断だけを削除する'
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Method -eq 'DELETE' -and $_.Id -like "/subscriptions/$failedSub/*/diagnosticSettings/*" }).Count -eq 0) '失敗Subの診断削除へ進まない'
        $report = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'delete_failures.csv'))
        Assert-Replay ($report.Count -eq 1 -and $report[0].SubscriptionId -eq $failedSub -and $report[0].ResourceId -eq $firstOld.Id) '停止したSubと設定IDをCSVへ記録する'
        Assert-Replay ($report[0].Reason -like '*TEST_FAILURE*' -and $report[0].Expected -like '*dataCollectionRuleId*') '原因と元の設定値をCSVへ記録する'
        Assert-Replay ($global:ProceduralFixture.LastError.Exception.Message -like '*delete_failures.csv*') '正常Subの完了後も工程全体は失敗にする'
        Reset-Observation
        Invoke-ReplayStep delete
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Method -eq 'DELETE').Count -eq 2) '再実行は失敗Subの未削除だけを処理する'
        Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSub -Except).Count -eq 0) '再実行で正常Subを書き直さない'
        foreach ($old in $records.OldSettings) {
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($old.Id)) '再開後は旧を全削除'
        }
        Assert-Replay ((Get-FileHash (Join-Path $global:ProceduralFixture.Repository 'targets.csv')).Hash -eq $csvHash) '同じCSVで削除を再開する'
        foreach ($file in Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev')) {
            Assert-Replay ((Get-FileHash $file.FullName).Hash -eq $recordHashes[$file.Name]) '削除再開で作業記録を変更しない'
        }
        Assert-Replay (-not (Test-Path (Join-Path $global:ProceduralFixture.Repository 'delete_failures.csv'))) '削除成功後は前回の失敗CSVを除く'
        Reset-Observation
        Invoke-ReplayStep delete
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '復旧後の削除再実行は変更0'
        Assert-Replay (-not (Test-Path (Join-Path $global:ProceduralFixture.Repository 'delete_failures.csv'))) '復旧後の再実行でも失敗CSVを残さない'
        Invoke-ReplayStep rollback
    }
    Invoke-ReplayCase '診断削除の失敗では同じSubの後続を止め、ほかのSubの診断は削除する' {
        $firstSub = $global:ProceduralFixture.Subscriptions[0]
        $parent = "/subscriptions/$firstSub/resourceGroups/rg-source/providers/Microsoft.Test/widgets/source-second"
        $global:ProceduralFixture.Inventory += [pscustomobject]@{
            id = $parent
            type = 'Microsoft.Test/widgets'
            location = 'japaneast'
        }
        Add-FixtureDiagnostic $parent
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $failedRecord = @($records | Where-Object { $_.Target.SubscriptionId -eq $firstSub })[0]
        $first = @($failedRecord.OldSettings | Where-Object Kind -eq 'Diagnostic')[0]
        $global:ProceduralFixture.Failures["DELETE $($first.Id)"] = 4
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        foreach ($record in $records) {
            foreach ($old in $record.OldSettings) {
                $retain = $record.Target.SubscriptionId -eq $firstSub -and $old.Kind -eq 'Diagnostic'
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id) -eq $retain) '関連は全Subで削除し、診断は失敗Subだけ残す'
            }
        }
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Method -eq 'DELETE').Count -eq 3) '正常な2関連と別Subの診断だけを削除する'
        $remaining = @($failedRecord.OldSettings | Where-Object { $_.Kind -eq 'Diagnostic' -and $_.Id -ne $first.Id })[0]
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Method -eq 'DELETE' -and $_.Id -eq $remaining.Id }).Count -eq 0) '失敗Subの次の診断へDELETEを送らない'
        Invoke-ReplayStep rollback
    }
    Invoke-ReplayCase '複数Subで削除が失敗しても各Subを一度だけ記録し、残りの診断は削除しない' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        foreach ($old in @($records.OldSettings | Where-Object Kind -eq 'Association')) {
            $global:ProceduralFixture.Failures["DELETE $($old.Id)"] = 4
        }
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        $report = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'delete_failures.csv'))
        Assert-Replay ($report.Count -eq 2 -and @($report.SubscriptionId | Select-Object -Unique).Count -eq 2) '最初の失敗を上書きせず2Subの失敗を残す'
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Method -eq 'DELETE').Count -eq 0) '失敗Subの診断はどちらも削除しない'
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '2Subとも旧設定を残す'
        }
        Invoke-ReplayStep delete
    }
    Invoke-ReplayCase '全件確認を通過した直後の旧設定変更でも失敗Subの残りだけを止める' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $first = @($records.OldSettings | Where-Object Kind -eq 'Association')[0]
        $failedSub = ($first.Id -split '/')[2]
        $verifyPath = Join-Path $global:ProceduralFixture.Repository 'step2_verify.ps1'
        Add-Content $verifyPath "`n`$global:ProceduralFixture.Resources['$($first.Id)'].properties.description = 'changed-after-global-verify'"
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        $verification = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'verify_results.csv'))
        Assert-Replay ($verification.Count -gt 0 -and $verification.Result -notcontains 'NG') '全Subの事前確認を通過してから旧設定を変更する'
        foreach ($record in $records) {
            foreach ($old in $record.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id) -eq ($record.Target.SubscriptionId -eq $failedSub)) '直前変更のSubを止め、正常Subは完了する'
            }
        }
        $report = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'delete_failures.csv'))
        Assert-Replay ($report.Count -eq 1 -and $report[0].Reason -eq '削除直前に旧設定が変更されています。') '直前の旧設定変更理由を残す'
    }
    Invoke-ReplayCase '全件確認を通過した直後の新設定欠落でも失敗Subの旧設定を保持する' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $firstRecord = $records[0]
        $failedSub = $firstRecord.Target.SubscriptionId
        $replacement = @($firstRecord.NewSettings | Where-Object Kind -eq 'Association')[0]
        $verifyPath = Join-Path $global:ProceduralFixture.Repository 'step2_verify.ps1'
        Add-Content $verifyPath "`n`$null = `$global:ProceduralFixture.Resources.Remove('$($replacement.Id)')"
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        $verification = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'verify_results.csv'))
        Assert-Replay ($verification.Count -gt 0 -and $verification.Result -notcontains 'NG') '全Subの事前確認を通過してから新設定をなくす'
        foreach ($record in $records) {
            foreach ($old in $record.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id) -eq ($record.Target.SubscriptionId -eq $failedSub)) '新設定のないSubの旧設定を残し、正常Subは完了する'
            }
        }
        $report = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'delete_failures.csv'))
        Assert-Replay ($report.Count -eq 1 -and $report[0].Reason -eq '削除直前の新設定が記録と一致しません。') '直前の新設定欠落理由を残す'
    }
    Invoke-ReplayCase 'copy後に増えた旧対象をverify/deleteが無視しない' {
        Invoke-ReplayStep copy
        $subscription = $global:ProceduralFixture.Subscriptions[1]
        $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Test/widgets/added-later"
        $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = 'Microsoft.Test/widgets'; location = 'japaneast' }
        Add-FixtureDiagnostic $parent
        Reset-Observation
        Invoke-ReplayStep verify -ExpectFailure
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '未保存の旧対象では変更0'
    }
    Invoke-ReplayCase '削除直前に旧設定が変われば以降の削除を止める' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $first = @($records.OldSettings | Where-Object Kind -eq 'Association')[0]
        $global:ProceduralFixture.Resources[$first.Id].properties.dataCollectionRuleId = '/externally-changed-rule'
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        $failedSub = ($first.Id -split '/')[2]
        foreach ($record in $records) {
            foreach ($old in $record.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id) -eq ($record.Target.SubscriptionId -eq $failedSub)) '旧関連の直前変更では失敗Subの残りだけを止める'
            }
        }
    }
    Invoke-ReplayCase '指定Subだけを切り戻し、他Subはそのまま残す' {
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        $records = @(Get-FixtureRecords)
        $selected = $global:ProceduralFixture.Subscriptions[0]
        $outside = $global:ProceduralFixture.Subscriptions[1]
        Reset-Observation
        Invoke-ReplayStep rollback -SubscriptionIds @($selected)
        Assert-Replay (@(Get-FixtureSubscriptionWrites $outside).Count -eq 0) '対象外Subへの変更0'
        foreach ($old in @($records | Where-Object { $_.Target.SubscriptionId -eq $selected }).OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '指定Subの旧を復元'
        }
        foreach ($old in @($records | Where-Object { $_.Target.SubscriptionId -eq $outside }).OldSettings) {
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($old.Id)) '対象外Subは削除後状態を保持'
        }
        Invoke-ReplayStep rollback -SubscriptionIds @($outside)
    }
    Invoke-ReplayCase '不明Sub指定のrollbackは変更前に拒否する' {
        Invoke-ReplayStep copy
        Reset-Observation
        Invoke-ReplayStep rollback -SubscriptionIds @('33333333-3333-3333-3333-333333333333') -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '不明Subで変更0'
    }
    foreach ($failureKind in @('Association', 'Diagnostic')) {
        Invoke-ReplayCase "旧$failureKind 復元失敗はそのSubの新設定を残し、他Sub完了後に再実行できる" {
            $failedSub = $global:ProceduralFixture.Subscriptions[0]
            $healthySub = $global:ProceduralFixture.Subscriptions[1]
            if ($failureKind -eq 'Diagnostic') {
                $parent = "/subscriptions/$failedSub/resourceGroups/rg-source/providers/Microsoft.Test/widgets/remaining"
                $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = 'Microsoft.Test/widgets'; location = 'japaneast' }
                Add-FixtureDiagnostic $parent
            }
            Invoke-ReplayStep copy
            Invoke-ReplayStep delete
            $records = @(Get-FixtureRecords)
            $failed = @($records | Where-Object { $_.Target.SubscriptionId -eq $failedSub })[0]
            $healthy = @($records | Where-Object { $_.Target.SubscriptionId -eq $healthySub })[0]
            $old = @($failed.OldSettings | Where-Object Kind -eq $failureKind)[0]
            $recordPath = Join-Path $global:ProceduralFixture.Repository "records/dev/$failedSub.json"
            $recordHash = (Get-FileHash $recordPath).Hash
            $global:ProceduralFixture.Failures["PUT $($old.Id)"] = 4
            Reset-Observation
            Invoke-ReplayStep rollback -ExpectFailure
            $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))
            Assert-Replay ($failures.Count -eq 1 -and $failures[0].SubscriptionId -eq $failedSub -and $failures[0].ResourceId -eq $old.Id) '失敗Subと復元できなかったIDを1行記録'
            # 除外一覧の変数は健康Subの取消でも書き換えるため、IDではなく一覧の中身で確かめる。
            $failedNewIds = @($failed.NewSettings | Where-Object Kind -ne 'Variable' | ForEach-Object Id)
            Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -in $failedNewIds }).Count -eq 0) '旧復元失敗Subの新設定は一つも取り消さない'
            foreach ($setting in $failed.NewSettings) {
                Assert-Replay (Test-FixtureSettingExists $setting) '失敗Subの新設定と除外一覧のSub IDを保持'
            }
            foreach ($setting in @($failed.OldSettings | Where-Object Kind -eq 'Diagnostic')) {
                Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($setting.Id)) '失敗Subの残り旧診断設定は復元しない'
            }
            foreach ($setting in $healthy.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($setting.Id)) '健康Subの旧設定はすべて復元'
            }
            foreach ($setting in @($healthy.NewSettings | Where-Object { -not $_.KeepOnRollback })) {
                Assert-Replay (-not (Test-FixtureSettingExists $setting)) '健康Subの新設定取消は完了'
            }
            Assert-Replay (-not $global:ProceduralFixture.UnsafeNewDelete) '新設定の取消前に同じSubの旧設定は復元済み'
            Reset-Observation
            Invoke-ReplayStep rollback
            Assert-Replay (@(Get-FixtureSubscriptionWrites $healthySub).Count -eq 0) '再実行で健康Subを書き直さない'
            foreach ($setting in $records.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($setting.Id)) '原因解消後は全旧設定が復元済み'
            }
            Assert-Replay ((Get-FileHash $recordPath).Hash -eq $recordHash) '失敗後の再実行もBodyとBeforeの記録を変更しない'
            Assert-Replay (-not (Test-Path (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))) '成功した再実行で失敗CSVを除く'
            Reset-Observation
            Invoke-ReplayStep rollback
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '復旧後の再実行は変更0'
        }
    }
    Invoke-ReplayCase '新設定の取消失敗はそのSubだけ停止し、他Sub完了後に未完了だけ再実行する' {
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        $records = @(Get-FixtureRecords)
        $failedSub = $global:ProceduralFixture.Subscriptions[0]
        $healthySub = $global:ProceduralFixture.Subscriptions[1]
        $failed = @($records | Where-Object { $_.Target.SubscriptionId -eq $failedSub })[0]
        $setting = @($failed.NewSettings | Where-Object Kind -eq 'Association')[0]
        $global:ProceduralFixture.Failures["DELETE $($setting.Id)"] = 4
        Reset-Observation
        Invoke-ReplayStep rollback -ExpectFailure
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '新取消失敗でも全Subの旧復元は完了'
        }
        $failedNewIds = @($failed.NewSettings | Where-Object Kind -ne 'Variable' | ForEach-Object Id)
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -in $failedNewIds }).Count -eq 0) '失敗Subは残りの新設定取消を開始しない'
        $failedExclusion = @($failed.NewSettings | Where-Object Kind -eq 'Variable')[0]
        Assert-Replay (Test-FixtureSettingExists $failedExclusion) '失敗Subは除外一覧からも外さない'
        $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))
        Assert-Replay ($failures.Count -eq 1 -and $failures[0].ResourceId -eq $setting.Id) '取消失敗のIDを記録'
        $healthy = @($records | Where-Object { $_.Target.SubscriptionId -eq $healthySub })[0]
        foreach ($new in @($healthy.NewSettings | Where-Object { -not $_.KeepOnRollback })) {
            Assert-Replay (-not (Test-FixtureSettingExists $new)) '新取消失敗でも健康Subの新取消は完了'
        }
        Reset-Observation
        Invoke-ReplayStep rollback
        Assert-Replay (@(Get-FixtureSubscriptionWrites $healthySub).Count -eq 0) '取消再実行で健康Subの変更0'
        Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($setting.Id)) '再実行で未完了の新設定取消が完了'
        Assert-Replay (-not $global:ProceduralFixture.UnsafeNewDelete) '取消再実行も旧復元済み'
    }
    Invoke-ReplayCase '既存DCRのBefore復元失敗後も他Subを戻し、再実行で元のDCRと関連へ戻る' {
        foreach ($sub in $global:ProceduralFixture.Subscriptions) {
            $ids = Get-FixtureIds $sub
            Add-FixtureResource $ids.Dcr @{
                location = 'japaneast'; kind = 'Windows'; tags = @{ keep = 'before' }
                properties = @{
                    description = '元のDCR'
                    dataSources = @{ windowsEventLogs = @(@{ name = 'before'; streams = @('Microsoft-Event'); xPathQueries = @('Application!*') }) }
                    destinations = @{ logAnalytics = @(@{ name = 'before'; workspaceResourceId = '/old-workspace'; workspaceId = 'readonly-guid' }) }
                    dataFlows = @(@{ streams = @('Microsoft-Event'); destinations = @('before') })
                    immutableId = 'readonly'; provisioningState = 'Succeeded'
                }
            }
            $machine = @($global:ProceduralFixture.Inventory | Where-Object { $_.id -like "/subscriptions/$sub/*/old-related" })[0].id
            Add-FixtureResource "$machine/providers/Microsoft.Insights/dataCollectionRuleAssociations/dcr-new" @{
                properties = @{ description = '元の新側関連'; dataCollectionRuleId = '/legacy-other-dcr'; dataCollectionEndpointId = '/legacy-dce'; provisioningState = 'Succeeded' }
            }
        }
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        $records = @(Get-FixtureRecords)
        $failedSub = $global:ProceduralFixture.Subscriptions[0]
        $healthySub = $global:ProceduralFixture.Subscriptions[1]
        $failedIds = Get-FixtureIds $failedSub
        $healthyIds = Get-FixtureIds $healthySub
        $recordPath = Join-Path $global:ProceduralFixture.Repository "records/dev/$failedSub.json"
        $recordHash = (Get-FileHash $recordPath).Hash
        $global:ProceduralFixture.Failures["PUT $($failedIds.Dcr)"] = 4
        Reset-Observation
        Invoke-ReplayStep rollback -ExpectFailure
        $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))
        Assert-Replay ($failures.Count -eq 1 -and $failures[0].ResourceId -eq $failedIds.Dcr) 'Before復元失敗のIDを記録'
        Assert-Replay ($global:ProceduralFixture.Resources[$healthyIds.Dcr].properties.description -eq '元のDCR') '健康Subの既存DCRはBeforeへ復元済み'
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) 'Before復元失敗でも全旧設定は復元済み'
        }
        Reset-Observation
        Invoke-ReplayStep rollback
        Assert-Replay (@(Get-FixtureSubscriptionWrites $healthySub).Count -eq 0) 'Before再実行でも健康Subは変更0'
        foreach ($sub in $global:ProceduralFixture.Subscriptions) {
            $ids = Get-FixtureIds $sub
            $record = @($records | Where-Object { $_.Target.SubscriptionId -eq $sub })[0]
            $association = @($record.NewSettings | Where-Object Kind -eq 'Association')[0]
            Assert-Replay ($global:ProceduralFixture.Resources[$ids.Dcr].properties.description -eq '元のDCR') '再実行後DCRをBeforeへ復元'
            Assert-Replay ($global:ProceduralFixture.Resources[$association.Id].properties.dataCollectionRuleId -eq '/legacy-other-dcr') '再実行後関連をBeforeへ復元'
        }
        Assert-Replay ((Get-FileHash $recordPath).Hash -eq $recordHash) '失敗と再実行でBefore記録は不変'
    }
    Invoke-ReplayCase '複数Subの復元失敗を全件CSVへ記録し、原因解消後に再実行できる' {
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        $records = @(Get-FixtureRecords)
        foreach ($record in $records) {
            $old = @($record.OldSettings | Where-Object Kind -eq 'Association')[0]
            $global:ProceduralFixture.Failures["PUT $($old.Id)"] = 4
        }
        Reset-Observation
        Invoke-ReplayStep rollback -ExpectFailure
        $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))
        Assert-Replay ($failures.Count -eq $records.Count) '各失敗Subの理由を漏れなくCSVへ残す'
        Assert-Replay (@($failures.SubscriptionId | Sort-Object -Unique).Count -eq $records.Count) 'Subごとに失敗1行'
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Method -eq 'DELETE').Count -eq 0) '両Sub旧復元失敗中は新取消0'
        Reset-Observation
        Invoke-ReplayStep rollback
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '複数失敗後も全旧設定を復元できる'
        }
        Assert-Replay (-not (Test-Path (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))) '全件成功後は失敗CSVを残さない'
    }
    Invoke-ReplayCase '切戻し対象が外部変更されたら上書きしない' {
        Invoke-ReplayStep copy
        $new = @((Get-FixtureRecords).NewSettings | Where-Object Kind -eq 'Diagnostic')[0]
        $global:ProceduralFixture.Resources[$new.Id].properties.logs[0].enabled = $false
        Reset-Observation
        Invoke-ReplayStep rollback -ExpectFailure
        $failedSubscription = ($new.Id -split '/')[2]
        Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSubscription).Count -eq 0) '外部変更があるSubは復元も削除も開始しない'
        Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSubscription -Except).Count -gt 0) '外部変更がないSubは切り戻す'
    }
    Invoke-ReplayCase '保存先GET失敗を未存在と扱わず削除前に停止する' {
        Invoke-ReplayStep copy
        $workspace = @((Get-FixtureRecords).Destinations | Where-Object Kind -eq 'Workspace')[0]
        $global:ProceduralFixture.Failures["GET $($workspace.Id)"] = 8
        Reset-Observation
        Invoke-ReplayStep verify -ExpectFailure
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'GET失敗で変更0'
    }
    Invoke-ReplayCase '書込み後の期待値不一致を失敗一覧に出す' {
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        $global:ProceduralFixture.BadReadbackId = $ids.Workspace
        Invoke-ReplayStep copy -ExpectFailure
        $report = Import-Csv (Join-Path $global:ProceduralFixture.Repository 'copy_failures.csv') -Encoding UTF8
        Assert-Replay (@($report | Where-Object ResourceId -eq $ids.Workspace).Count -eq 1) '失敗IDを手動対応CSVへ記録'
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '読戻し不一致のまま旧を削除しない'
    }
    # ---
    # 通信が一時的に失敗した場合だけ再送し、証明書エラーや利用者の中断では止める。
    # ---
    Invoke-ReplayCase '接続断・本文切断・通信timeoutから同じ要求で復旧する' {
        $path = "/subscriptions/$($global:ProceduralFixture.Subscriptions[0])/resources"
        foreach ($type in @('Disconnect', 'BodyEnded', 'Dns', 'LegacyDns', 'Timeout', 'OperationTimeout')) {
            $global:ProceduralFixture.TransportFailures["GET $path"] = @{ Type = $type; Remaining = 1 }
            $beforeSleep = $global:ProceduralFixture.SleepCalls
            Reset-Observation
            Invoke-ReplayStep precheck
            Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -eq $path).Count -eq 2) '失われた通信だけ再試行'
            Assert-Replay ($global:ProceduralFixture.SleepCalls -eq $beforeSleep + 1) '再試行前に待機'
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '接続回復でも資源変更なし'
        }
    }
    Invoke-ReplayCase '通信断が続けば最大4回で止まり旧設定を残す' {
        $path = "/subscriptions/$($global:ProceduralFixture.Subscriptions[0])/resources"
        $global:ProceduralFixture.TransportFailures["GET $path"] = @{ Type = 'Disconnect'; Remaining = 10 }
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -eq $path).Count -eq 4) '通信再試行は4回まで'
        Assert-Replay ($global:ProceduralFixture.SleepCalls -eq 3) '失敗した最後の試行後は待機しない'
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '通信失敗で書込みなし'
    }
    Invoke-ReplayCase 'TLS・明示中断・非通信IO・JSON不正を再試行しない' {
        $path = "/subscriptions/$($global:ProceduralFixture.Subscriptions[0])/resources"
        foreach ($type in @('Tls', 'Cancel', 'CancelSocket', 'OperationCancel', 'OtherIo')) {
            $global:ProceduralFixture.TransportFailures["GET $path"] = @{ Type = $type; Remaining = 10 }
            Reset-Observation
            Invoke-ReplayStep precheck -ExpectFailure
            Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -eq $path).Count -eq 1) '通信回復対象外は再送しない'
            Assert-Replay ($global:ProceduralFixture.SleepCalls -eq 0) '中断や恒久失敗は待機しない'
        }
        $global:ProceduralFixture.TransportFailures.Clear()
        $global:ProceduralFixture.InvalidJsonKeys = @("GET $path")
        Reset-Observation
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -eq $path).Count -eq 1) 'JSON不正はIWRの外で失敗し再送しない'
    }
    Invoke-ReplayCase '429・503はRetryAfterを守って従来どおり再試行する' {
        $path = "/subscriptions/$($global:ProceduralFixture.Subscriptions[0])/resources"
        foreach ($status in @(429, 503)) {
            $global:ProceduralFixture.HttpFailures["GET $path"] = @{ Status = $status; Code = 'TEST_TRANSIENT'; Remaining = 1; RetryAfter = 3 }
            Reset-Observation
            Invoke-ReplayStep precheck
            Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -eq $path).Count -eq 2) '一時HTTPだけ再試行'
            Assert-Replay ($global:ProceduralFixture.SleepSeconds[-1] -eq 3) '指定されたRetryAfter秒待つ'
        }
    }
    Invoke-ReplayCase 'DELETE応答喪失後の404だけを削除済みとして継続する' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $deleted = @($records.OldSettings | Where-Object Kind -eq 'Association')[0]
        $global:ProceduralFixture.LoseDeleteResponseId = $deleted.Id
        Reset-Observation
        Invoke-ReplayStep delete
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Method -eq 'DELETE' -and $_.Id -eq $deleted.Id }).Count -eq 2) '削除実行後の応答喪失と404再確認'
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Method -eq 'DELETE' -and $_.Id -eq $deleted.Id }).Count -eq 1) '実体の削除は1回だけ'
        foreach ($old in $records.OldSettings) { Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($old.Id)) '全旧設定を削除済み' }
        . (Join-Path $global:ProceduralFixture.Repository 'common.ps1') -SkipCsv
        $subscriptionId = $global:ProceduralFixture.Subscriptions[0]
        $failed = $false
        try { $null = Invoke-ArmRequest -Resource $deleted -Method Delete } catch { $failed = $true }
        Assert-Replay $failed '初回404を一律成功にはしない'
        $failed = $false
        try { $null = Invoke-ArmRequest -Resource $deleted } catch { $failed = $true }
        Assert-Replay $failed '非DELETEの404へ喪失フラグを引き継がない'
    }
    Invoke-ReplayCase 'Wait付きPUTは1回だけ送信し以後はBody無しGETで待つ' {
        Invoke-ReplayStep copy
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        $global:ProceduralFixture.PendingWriteStates[$ids.Workspace] = 'Updating'
        $global:ProceduralFixture.PendingReads[$ids.Workspace] = 6
        $global:ProceduralFixture.ClockStep = 60
        Reset-Observation
        . (Join-Path $global:ProceduralFixture.Repository 'common.ps1') -SkipCsv
        $subscriptionId = $global:ProceduralFixture.Subscriptions[0]
        $null = Invoke-ArmRequest $ids.Workspace -Method Put -ApiVersion '2023-09-01' -Body @{ location = 'japaneast'; properties = @{ retentionInDays = 90 } } -Wait
        $requests = @($global:ProceduralFixture.Requests | Where-Object Id -eq $ids.Workspace)
        Assert-Replay (@($requests | Where-Object Method -eq 'PUT').Count -eq 1) 'PUTを繰り返して作成を再開始しない'
        Assert-Replay (@($requests | Where-Object Method -eq 'GET').Count -eq 7) '5分後もSucceededまでGETを続ける'
        Assert-Replay (@($requests | Where-Object { $_.Method -eq 'GET' -and $_.HasBody }).Count -eq 0) 'GETへ書込み本文を持ち越さない'
    }
    Invoke-ReplayCase '作成待ちのFailed・Canceledは即停止する' {
        Invoke-ReplayStep copy
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        foreach ($state in @('Failed', 'Canceled')) {
            $global:ProceduralFixture.PendingReads[$ids.Workspace] = 1
            $global:ProceduralFixture.PendingStates[$ids.Workspace] = $state
            Reset-Observation
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '終端失敗状態には追加書込みしない'
            Assert-Replay ($global:ProceduralFixture.SleepCalls -eq 0) '終端失敗は待ち続けない'
        }
    }
    Invoke-ReplayCase '対応IWRだけ本文timeoutを設定し未対応環境へ余計なparameterを送らない' {
        . (Join-Path $global:ProceduralFixture.Repository 'common.ps1') -SkipCsv
        $subscriptionId = $global:ProceduralFixture.Subscriptions[0]
        $id = $global:ProceduralFixture.Inventory[0].id + '/providers/Microsoft.Insights/diagnosticSettings/old'
        $null = Invoke-ArmRequest $id -ApiVersion '2021-05-01-preview'
        Assert-Replay (@($global:ProceduralFixture.OperationTimeoutValues | Where-Object { $_ -eq 300 }).Count -eq 1) '対応IWRには本文timeout300秒を渡す'
        function Get-Command { param($Name) [pscustomobject]@{ Parameters = @{} } }
        $null = Invoke-ArmRequest $id -ApiVersion '2021-05-01-preview'
        Assert-Replay (@($global:ProceduralFixture.OperationTimeoutValues | Where-Object { $_ -eq 0 }).Count -eq 1) '未対応IWRへ新しいparameterを渡さない'
    }
    Invoke-ReplayCase '一時的な401は認証を更新して再試行する' {
        $global:ProceduralFixture.UnauthorizedReads = 1
        Invoke-ReplayStep precheck
        Assert-Replay ($global:ProceduralFixture.TokenReads -ge 2) '401でtoken再取得'
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '認証更新は設定変更なし'
    }
    Invoke-ReplayCase 'Storage以外の未登録providerは記録保存後に登録する' {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $provider = "/subscriptions/$subscription/providers/Microsoft.Insights"
        $global:ProceduralFixture.UnregisteredProviders[$provider] = 'NotRegistered'
        $global:ProceduralFixture.ProviderPendingReads[$provider] = 6
        $global:ProceduralFixture.ClockStep = 60
        Invoke-ReplayStep copy
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -eq "$provider/register" }).Count -eq 1) '必要providerを1回登録'
        Assert-Replay (-not $global:ProceduralFixture.WriteBeforeBackup) '登録より前に記録保存'
        Assert-Replay ($global:ProceduralFixture.ProviderPendingReads[$provider] -eq 0) '5分を超えてもRegisteredまで状態確認'
    }
    Invoke-ReplayCase '旧診断名と新診断名が同じでもNone側は旧を削除・復元する' -Diagnostic 'None' -Vm 'None' -Body {
        $parent = $global:ProceduralFixture.Inventory[0].id
        $oldId = "$parent/providers/Microsoft.Insights/diagnosticSettings/old"
        $old = $global:ProceduralFixture.Resources[$oldId]
        $global:ProceduralFixture.Resources.Remove($oldId)
        Add-FixtureResource "$parent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)" $old
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey("$parent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)")) '同名でも対象旧設定は削除'
        Invoke-ReplayStep rollback
        Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey("$parent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)")) '元の同名旧設定を復元'
    }
    Invoke-ReplayCase '指定2DCRでも対象外Subの関連を変更しない' {
        $outside = '/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/source/providers/Microsoft.Compute/virtualMachines/outside/providers/Microsoft.Insights/dataCollectionRuleAssociations/old'
        Add-FixtureResource $outside @{
            properties = @{ dataCollectionRuleId = $global:ProceduralFixture.OldDcrIds[0]; description = '対象外'; provisioningState = 'Succeeded' }
        }
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Id -eq $outside).Count -eq 0) '対象外Subの変更0'
        Assert-Replay ($global:ProceduralFixture.Resources[$outside].properties.description -eq '対象外') '対象外の設定保持'
    }
    Invoke-ReplayCase '未知の地域略称は事前確認で停止する' {
        $global:ProceduralFixture.Inventory[0].location = 'unknown-region'
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '未知地域の変更0'
    }
    Invoke-ReplayCase '対応する既存Waiverは切戻しでも保持する' {
        $configuration = & {
            . (Join-Path $global:ProceduralFixture.Repository 'common.ps1') -SkipCsv
            @($policyAssignments)
        }
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $assignment = $configuration[0]
        $name = ($assignment.Id -split '/')[-1]
        $id = "/subscriptions/$subscription/providers/Microsoft.Authorization/policyExemptions/log-migration-dev-$name"
        Add-FixtureResource $id @{
            properties = @{
                policyAssignmentId = $assignment.Id
                policyDefinitionReferenceIds = @($assignment.ReferenceIds)
                exemptionCategory = 'Waiver'
                assignmentScopeValidation = 'Default'
                expiresOn = $null
                resourceSelectors = @()
            }
        }
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($id)) 'もともとあったWaiverを残す'
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Id -eq $id).Count -eq 0) '既存一致Waiverへの書込み0'
    }
    Invoke-ReplayCase '内容の違う既存Waiverを上書きしない' {
        $configuration = & {
            . (Join-Path $global:ProceduralFixture.Repository 'common.ps1') -SkipCsv
            @($policyAssignments)
        }
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $name = ($configuration[0].Id -split '/')[-1]
        $id = "/subscriptions/$subscription/providers/Microsoft.Authorization/policyExemptions/log-migration-dev-$name"
        Add-FixtureResource $id @{ properties = @{ policyAssignmentId = '/other-assignment'; exemptionCategory = 'Mitigated' } }
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay (@(Get-FixtureSubscriptionWrites $subscription).Count -eq 0) '不一致WaiverのSubは準備を止める'
        Assert-Replay ($global:ProceduralFixture.Resources[$id].properties.policyAssignmentId -eq '/other-assignment') '既存値は保持'
    }
    Invoke-ReplayCase 'コピー途中の失敗状態から直接切り戻せる' {
        $parent = $global:ProceduralFixture.Inventory[0].id
        $global:ProceduralFixture.Failures["PUT $parent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"] = 4
        Invoke-ReplayStep copy -ExpectFailure
        $records = @(Get-FixtureRecords)
        Reset-Observation
        Invoke-ReplayStep rollback
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '元の旧設定を保持'
        }
        foreach ($setting in @($records.NewSettings | Where-Object Kind -in @('Diagnostic', 'Association'))) {
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($setting.Id)) '途中で追加された送信設定だけを除去'
        }
        Assert-Replay (-not $global:ProceduralFixture.UnsafeNewDelete) '途中copyの切戻しでも旧を先に確認'
    }
    Invoke-ReplayCase 'コピー完了後は旧設定を書き直さず切り戻せる' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        Reset-Observation
        Invoke-ReplayStep rollback
        foreach ($old in $records.OldSettings) {
            Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Id -eq $old.Id).Count -eq 0) '残っている旧設定に不要PUTなし'
        }
        Assert-Replay (-not $global:ProceduralFixture.UnsafeNewDelete) '旧保持を確認してから新を除去'
    }
    Invoke-ReplayCase '旧設定を一部削除した失敗状態から直接切り戻せる' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $second = @($records.OldSettings | Where-Object Kind -eq 'Association')[1]
        $global:ProceduralFixture.Failures["DELETE $($second.Id)"] = 4
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Method -eq 'DELETE').Count -eq 2) '失敗Subの残りを止め、正常Subの関連と診断を削除する'
        Invoke-ReplayStep rollback
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '一部削除した旧設定を全て戻す'
        }
        Assert-Replay (-not $global:ProceduralFixture.UnsafeNewDelete) '全旧復元前の新削除なし'
    }
    Invoke-ReplayCase 'DCR更新中の応答を待って完了を確認する' {
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        $global:ProceduralFixture.PendingReads[$ids.Dcr] = 2
        Invoke-ReplayStep copy
        Assert-Replay ($global:ProceduralFixture.SleepCalls -ge 2) 'Updatingの間は待機'
        Assert-Replay ($global:ProceduralFixture.PendingReads[$ids.Dcr] -eq 0) 'Succeededの読戻しまで取得'
        Invoke-ReplayStep verify
    }
    foreach ($pending in @(
        @{ Name = 'StorageのResolvingDnsを待って設定を完了する'; Kind = 'Storage'; State = 'ResolvingDns' },
        @{ Name = 'LAWのProvisioningを待って設定を完了する'; Kind = 'Workspace'; State = 'Provisioning' }
    )) {
        Invoke-ReplayCase $pending.Name -Vm 'None' -NoSources -Body {
            $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
            $id = $ids.($pending.Kind)
            $global:ProceduralFixture.PendingReads[$id] = 2
            $global:ProceduralFixture.PendingStates[$id] = $pending.State
            Invoke-ReplayStep copy
            Assert-Replay ($global:ProceduralFixture.PendingReads[$id] -eq 0) '途中状態を通過してから完了を確認'
            Assert-Replay ($global:ProceduralFixture.SleepCalls -ge 2) '作成中は間隔を空けて待機'
            Assert-Replay ($global:ProceduralFixture.Resources[$id].properties.provisioningState -eq 'Succeeded') '保存先がSucceeded'
            Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -eq $id -and $_.Method -eq 'PUT' }).Count -eq 1) '作成中の保存先へPUTを重ねない'
            Invoke-ReplayStep verify
        }
    }
    Invoke-ReplayCase '保存先の作成待ちは5分を超えても成功までGETだけで待つ' {
        Invoke-ReplayStep copy
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        $global:ProceduralFixture.PendingReads[$ids.Workspace] = 100
        $global:ProceduralFixture.ClockStep = 60
        Reset-Observation
        Invoke-ReplayStep copy
        Assert-Replay ($global:ProceduralFixture.SleepCalls -ge 100) '固定5分を超えても状態を確認する'
        Assert-Replay ($global:ProceduralFixture.PendingReads[$ids.Workspace] -eq 0) '成功の読戻しまで待機'
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '待機中は保存先を書き直さない'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase '総保持が1095でも既定値フラグのままなら明示設定する' {
        Invoke-ReplayStep copy
        $table = @((Get-FixtureRecords).Destinations | Where-Object Kind -eq 'Table')[0]
        Set-FixtureProperty $global:ProceduralFixture.Resources[$table.Id].properties 'totalRetentionInDaysAsDefault' $true
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '明示設定前の旧削除なし'
        Invoke-ReplayStep copy
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -eq $table.Id -and $_.Method -eq 'PATCH' }).Count -eq 1) '総保持を明示するPATCH1回'
        Assert-Replay (-not $global:ProceduralFixture.Resources[$table.Id].properties.totalRetentionInDaysAsDefault) '既定値フラグ解除'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase '変更前記録がなければ確認と削除を開始しない' {
        Invoke-ReplayStep verify -ExpectFailure
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '記録なしの変更0'
    }
    Invoke-ReplayCase '通常一覧にある主要タイプと子IDを同じ診断処理へ通す' {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $paths = @(
            'Microsoft.Web/sites/app',
            'Microsoft.Web/sites/function',
            'Microsoft.Web/sites/app/slots/slot',
            'Microsoft.ContainerService/managedClusters/aks',
            'Microsoft.Sql/servers/sql/databases/master',
            'Microsoft.CognitiveServices/accounts/foundry/projects/project',
            'Microsoft.KeyVault/vaults/vault',
            'Microsoft.ServiceBus/namespaces/bus'
        )
        foreach ($path in $paths) {
            $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/$path"
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = $path; location = 'japaneast' }
            Add-FixtureDiagnostic $parent
        }
        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
        Assert-Replay (@($record.OldSettings | Where-Object Kind -eq 'Diagnostic').Count -eq $paths.Count + 1) '一覧にある旧診断を全て保存'
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        foreach ($path in $paths) {
            $id = "/subscriptions/$subscription/resourceGroups/rg-source/providers/$path/providers/Microsoft.Insights/diagnosticSettings/old"
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($id)) '同じ汎用処理で元の診断へ復元'
        }
    }
    Invoke-ReplayCase 'DCRのInvalidOutputTableだけは反映を待って再試行する' {
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        $global:ProceduralFixture.HttpFailures["PUT $($ids.Dcr)"] = @{
            Status = 400
            Code = 'InvalidOutputTable: OUTPUT TABLE "Event" is not ready'
            Remaining = 1
        }
        Invoke-ReplayStep copy
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Id -eq $ids.Dcr }).Count -eq 2) '一時的なDCRエラーの後だけ再PUT'
        Assert-Replay ($global:ProceduralFixture.SleepCalls -ge 1) '出力Tableの反映を待つ'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase '組み込みSyslogの反映遅延が5分を超えてもDCRを完了する' {
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        $global:ProceduralFixture.HttpFailures["PUT $($ids.Dcr)"] = @{ Status = 400; Code = 'InvalidOutputTable: The table for the output stream "Microsoft-Syslog" is not available'; Remaining = 40 }
        $global:ProceduralFixture.ClockStep = 10
        Invoke-ReplayStep copy
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Id -eq $ids.Dcr }).Count -eq 41) '既知のテーブル反映だけ期限で打ち切らない'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase 'custom tableのInvalidOutputTableを反映待ちと誤認しない' {
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        foreach ($message in @('InvalidOutputTable: Custom_CL is invalid', 'InvalidOutputTable: output table "Custom_CL" is invalid; collected stream "Microsoft-Event"', 'InvalidOutputTable: collected stream "Microsoft-Event" is invalid', 'InvalidOutputTable: output stream "Microsoft-Event" uses table "Custom_CL" which is invalid')) {
            Reset-Observation
            $global:ProceduralFixture.HttpFailures["PUT $($ids.Dcr)"] = @{ Status = 400; Code = $message; Remaining = 10 }
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Id -eq $ids.Dcr }).Count -eq 1) 'custom tableや収集streamの言及だけでは再試行しない'
        }
    }
    Invoke-ReplayCase 'DCRの一般400は再試行せずそのSubを止める' {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        $ids = Get-FixtureIds $subscription
        $global:ProceduralFixture.HttpFailures["PUT $($ids.Dcr)"] = @{
            Status = 400
            Code = 'InvalidRequest: permanent error'
            Remaining = 10
        }
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Method -eq 'PUT' -and $_.Id -eq $ids.Dcr }).Count -eq 1) '一般400を何度も送信しない'
        Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -like "/subscriptions/$subscription/*/dataCollectionRuleAssociations/dcr-new" }).Count -eq 0) '失敗DCRへの新関連付けを開始しない'
        foreach ($old in @((Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription }).OldSettings)) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '一般400失敗時は旧設定保持'
        }
    }
    Invoke-ReplayCase '新診断の余分なWorkspaceとEventHubを許容しない' {
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $setting = @($records.NewSettings | Where-Object Kind -eq 'Diagnostic')[0]
        $actual = $global:ProceduralFixture.Resources[$setting.Id]
        Set-FixtureProperty $actual.properties 'workspaceId' '/unexpected-workspace'
        Set-FixtureProperty $actual.properties 'eventHubAuthorizationRuleId' '/unexpected-eventhub-rule'
        Set-FixtureProperty $actual.properties 'eventHubName' 'unexpected-hub'
        Reset-Observation
        Invoke-ReplayStep copy -ExpectFailure
        Invoke-ReplayStep verify -ExpectFailure
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '宛先追加を上書きせず旧も削除しない'
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '全旧設定を保持'
        }
    }
    Invoke-ReplayCase '既存DCRへの余分な収集源追加を許容せず切戻しも上書きしない' {
        $ids = Get-FixtureIds $global:ProceduralFixture.Subscriptions[0]
        Add-FixtureResource $ids.Dcr @{
            location = 'japaneast'
            properties = @{
                description = '元のDCR'
                dataSources = @{ windowsEventLogs = @(@{ name = 'before'; streams = @('Microsoft-Event'); xPathQueries = @('Application!*') }) }
                destinations = @{ logAnalytics = @(@{ name = 'before'; workspaceResourceId = '/old-workspace' }) }
                dataFlows = @(@{ streams = @('Microsoft-Event'); destinations = @('before') })
                provisioningState = 'Succeeded'
            }
        }
        Invoke-ReplayStep copy
        $actual = $global:ProceduralFixture.Resources[$ids.Dcr]
        Set-FixtureProperty $actual.properties.dataSources 'performanceCounters' @([pscustomobject]@{
            name = 'externally-added'
            streams = @('Microsoft-Perf')
            samplingFrequencyInSeconds = 60
            counterSpecifiers = @('\Processor(_Total)\% Processor Time')
        })
        Reset-Observation
        Invoke-ReplayStep verify -ExpectFailure
        Invoke-ReplayStep delete -ExpectFailure
        Invoke-ReplayStep rollback -ExpectFailure
        $failedSubscription = $global:ProceduralFixture.Subscriptions[0]
        Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSubscription).Count -eq 0) '余分な収集源があるSubはDCRも旧設定も上書きしない'
        Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSubscription -Except).Count -gt 0) 'DCRに変更がないSubは切り戻す'
        Assert-Replay ($global:ProceduralFixture.Resources[$ids.Dcr].properties.dataSources.performanceCounters[0].name -eq 'externally-added') '外部変更は保持'
    }
    Invoke-ReplayCase '共通の移行元指定が全Subの記録と違えば設定変更を始めない' {
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        $records = @(Get-FixtureRecords)
        $recordHashes = @{}
        foreach ($record in $records) {
            $path = Join-Path $global:ProceduralFixture.Repository "records/dev/$($record.Target.SubscriptionId).json"
            $recordHashes[$path] = (Get-FileHash $path).Hash
        }
        # 今回の指定値だけを変え、別の作業の記録を全Subへ適用しようとする状態にする。
        $commonPath = Join-Path $global:ProceduralFixture.Repository 'common.ps1'
        $common = Get-Content $commonPath -Raw -Encoding UTF8
        $common.Replace("'$($global:ProceduralFixture.SourceWorkspace)'", "'$($global:ProceduralFixture.SourceWorkspace)-other'") | Set-Content $commonPath -Encoding UTF8
        Reset-Observation
        Invoke-ReplayStep rollback -ExpectFailure
        $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))
        Assert-Replay ($failures.Count -eq $records.Count -and @($failures.SubscriptionId | Sort-Object -Unique).Count -eq $records.Count) '共通指定が違う場合は全Subを失敗として報告する'
        Assert-Replay ($global:ProceduralFixture.Requests.Count -eq 0 -and $global:ProceduralFixture.Writes.Count -eq 0) '全記録が不一致ならAzureへの取得も書込みも始めない'
        foreach ($path in $recordHashes.Keys) {
            Assert-Replay ((Get-FileHash $path).Hash -eq $recordHashes[$path]) '不一致の作業記録をそのまま残す'
        }
    }
    # 記録を読めない場合も、現在値の取得に失敗した場合も、そのSubを変更せず他を戻す。
    foreach ($recordError in @('JSON破損', '環境の相違', '別Subの設定ID')) {
        Invoke-ReplayCase "記録の$recordError は該当Subだけ保留し、記録修正後に再実行できる" {
            Invoke-ReplayStep copy
            Invoke-ReplayStep delete
            $records = @(Get-FixtureRecords)
            $failedSubscription = $global:ProceduralFixture.Subscriptions[0]
            $healthyRecord = @($records | Where-Object { $_.Target.SubscriptionId -ne $failedSubscription })[0]
            $recordPath = Join-Path $global:ProceduralFixture.Repository "records/dev/$failedSubscription.json"
            $originalBytes = [IO.File]::ReadAllBytes($recordPath)
            if ($recordError -eq 'JSON破損') {
                [IO.File]::WriteAllText($recordPath, '{invalid-json', [Text.Encoding]::UTF8)
            }
            else {
                $saved = Get-Content $recordPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
                if ($recordError -eq '環境の相違') {
                    $saved.Context.SourceWorkspace = '/other-workspace'
                }
                else {
                    $saved.OldSettings[0].Id = $saved.OldSettings[0].Id.Replace($failedSubscription, $healthyRecord.Target.SubscriptionId)
                }
                $saved | ConvertTo-Json -Depth 50 | Set-Content $recordPath -Encoding UTF8
            }
            $invalidRecordHash = (Get-FileHash $recordPath).Hash
            Reset-Observation
            Invoke-ReplayStep rollback -ExpectFailure
            $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))
            Assert-Replay ($failures.Count -eq 1 -and $failures[0].SubscriptionId -eq $failedSubscription) '読めない記録のSubと理由を1行に記録する'
            Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSubscription).Count -eq 0) '不正な記録のSubに書き込まない'
            Assert-Replay ((Get-FileHash $recordPath).Hash -eq $invalidRecordHash) '不正な記録を勝手に書き換えない'
            foreach ($old in $healthyRecord.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '正常Subの旧設定を復元する'
            }
            foreach ($setting in @($healthyRecord.NewSettings | Where-Object { -not $_.KeepOnRollback -and -not $_.Before })) {
                Assert-Replay (-not (Test-FixtureSettingExists $setting)) '正常Subの新設定と今回の適用除外を取り消す'
            }
            [IO.File]::WriteAllBytes($recordPath, $originalBytes)
            Reset-Observation
            Invoke-ReplayStep rollback
            Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSubscription -Except).Count -eq 0) '再実行で完了済みSubを変更しない'
            Assert-Replay (((Get-FixtureExcludedIds).Ids -join ',') -ceq $global:ProceduralFixture.PreexcludedId) '再実行後の除外一覧は作業前の値に戻る'
            foreach ($old in $records.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '記録修正後に全旧設定を復元できる'
            }
            Assert-Replay (-not (Test-Path (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))) '全Subが成功したら失敗CSVを残さない'
        }
    }
    Invoke-ReplayCase '切戻し前のGET失敗は該当Subだけ保留し、再実行で残りを戻せる' {
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        $records = @(Get-FixtureRecords)
        $failedSubscription = $global:ProceduralFixture.Subscriptions[0]
        $failedRecord = @($records | Where-Object { $_.Target.SubscriptionId -eq $failedSubscription })[0]
        $setting = @($failedRecord.NewSettings | Where-Object Kind -eq 'Diagnostic')[0]
        $global:ProceduralFixture.Failures["GET $($setting.Id)"] = 4
        Reset-Observation
        Invoke-ReplayStep rollback -ExpectFailure
        $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'rollback_failures.csv'))
        Assert-Replay ($failures.Count -eq 1 -and $failures[0].SubscriptionId -eq $failedSubscription -and $failures[0].ResourceId -eq $setting.Id) 'GET失敗のSubと設定IDを記録する'
        Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSubscription).Count -eq 0) '取得できないSubに書き込まない'
        foreach ($old in @($records | Where-Object { $_.Target.SubscriptionId -ne $failedSubscription }).OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) 'GET失敗がないSubは旧設定へ戻す'
        }
        Reset-Observation
        Invoke-ReplayStep rollback
        Assert-Replay (@(Get-FixtureSubscriptionWrites $failedSubscription -Except).Count -eq 0) 'GET失敗解消後も完了済みSubを書き直さない'
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '再実行で全旧設定を復元する'
        }
    }
    Invoke-ReplayCase '未選択Subの記録JSONが壊れていても指定Subだけを切り戻せる' {
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        $records = @(Get-FixtureRecords)
        $selected = $global:ProceduralFixture.Subscriptions[0]
        $outside = $global:ProceduralFixture.Subscriptions[1]
        $outsidePath = Join-Path $global:ProceduralFixture.Repository "records/dev/$outside.json"
        [IO.File]::WriteAllText($outsidePath, '{invalid-json', [Text.Encoding]::UTF8)
        $beforeHash = (Get-FileHash $outsidePath -Algorithm SHA256).Hash
        Reset-Observation
        Invoke-ReplayStep rollback -SubscriptionIds @($selected)
        Assert-Replay (@(Get-FixtureSubscriptionWrites $outside).Count -eq 0) '壊れた未選択Subへの変更0'
        Assert-Replay ($beforeHash -eq (Get-FileHash $outsidePath -Algorithm SHA256).Hash) '未選択のJSONもそのまま残す'
        foreach ($old in @($records | Where-Object { $_.Target.SubscriptionId -eq $selected }).OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '指定Subは正常に旧設定へ復元'
        }
    }
    Invoke-ReplayCase '実runspaceで5件以上の診断GETとPUTを処理する' {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        foreach ($number in 1..8) {
            $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Test/widgets/parallel-$number"
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = 'Microsoft.Test/widgets'; location = 'japaneast' }
            Add-FixtureDiagnostic $parent
        }
        Invoke-ReplayStep copy
        $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
        $diagnostics = @($record.NewSettings | Where-Object Kind -eq 'Diagnostic')
        Assert-Replay ($diagnostics.Count -eq 11) '旧9対象と新LAW・移行先DCR自身の診断を記録'
        foreach ($setting in $diagnostics) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($setting.Id)) '並列処理に欠落なし'
        }
        $workers = @($global:ProceduralFixture.Requests | Where-Object { $_.RunspaceId -ne $script:mainRunspaceId })
        Assert-Replay (@($workers | Where-Object { $_.Method -eq 'GET' -and $_.Id -like '*/diagnosticSettings' }).Count -ge 5) '別runspaceから診断GET5件以上'
        Assert-Replay (@($workers | Where-Object { $_.Method -eq 'PUT' -and $_.Id -like "*/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)" }).Count -ge 5) '別runspaceから診断PUT5件以上'
        Assert-Replay ($global:ProceduralFixture.WorkerRunspaceIds.Count -ge 2) '複数の実runspaceを使用'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase '並列worker1件の失敗を記録し再実行で欠落だけを補う' {
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        foreach ($number in 1..8) {
            $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Test/widgets/parallel-$number"
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = 'Microsoft.Test/widgets'; location = 'japaneast' }
            Add-FixtureDiagnostic $parent
        }
        $failedId = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Test/widgets/parallel-3/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
        $global:ProceduralFixture.Failures["PUT $failedId"] = 4
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($failedId)) '失敗workerだけが未完了'
        $records = @(Get-FixtureRecords)
        foreach ($old in $records.OldSettings) {
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '並列失敗中も旧設定を保持'
        }
        Reset-Observation
        Invoke-ReplayStep copy
        $puts = @($global:ProceduralFixture.Writes | Where-Object { $_.Method -eq 'PUT' -and $_.Id -like "*/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)" })
        Assert-Replay ($puts.Count -eq 1 -and $puts[0].Id -eq $failedId) '再実行は失敗1件だけPUT'
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        Assert-Replay (-not $global:ProceduralFixture.UnsafeNewDelete) '並列後も旧復元順序を維持'
    }
    foreach ($identityType in @('SystemAssigned', 'None', 'SystemAssigned, UserAssigned')) {
        Invoke-ReplayCase "既存DCRのIdentity[$identityType]を維持して全工程と切戻しを行う" {
            $subscription = $global:ProceduralFixture.Subscriptions[0]
            $ids = Get-FixtureIds $subscription
            $identity = @{
                type = $identityType
                principalId = 'readonly-system-principal'
                tenantId = 'readonly-tenant'
            }
            $identityIds = @()
            if ($identityType -like '*UserAssigned*') {
                $identityIds = @(
                    "/subscriptions/$subscription/resourceGroups/identity/providers/Microsoft.ManagedIdentity/userAssignedIdentities/first",
                    "/subscriptions/$subscription/resourceGroups/identity/providers/Microsoft.ManagedIdentity/userAssignedIdentities/second"
                )
                $identity.userAssignedIdentities = @{}
                foreach ($identityId in $identityIds) {
                    $identity.userAssignedIdentities[$identityId] = @{ principalId = 'readonly-user-principal'; clientId = 'readonly-user-client' }
                }
            }
            Add-FixtureResource $ids.Dcr @{
                location = 'japaneast'
                identity = $identity
                properties = @{
                    description = 'Identity確認用の既存DCR'
                    dataSources = @{ windowsEventLogs = @(@{ name = 'before'; streams = @('Microsoft-Event'); xPathQueries = @('Application!*') }) }
                    destinations = @{ logAnalytics = @(@{ name = 'before'; workspaceResourceId = '/old-workspace' }) }
                    dataFlows = @(@{ streams = @('Microsoft-Event'); destinations = @('before') })
                    provisioningState = 'Succeeded'
                }
            }
            Invoke-ReplayStep copy
            $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
            $saved = @($record.NewSettings | Where-Object Kind -eq 'Dcr')[0]
            Assert-Replay ($saved.Before.identity.type -ceq $identityType) '変更前のidentity.typeを保存'
            Assert-Replay ('principalId' -notin $saved.Before.identity.PSObject.Properties.Name -and 'tenantId' -notin $saved.Before.identity.PSObject.Properties.Name) 'Beforeから読取り専用のシステムIDを除去'
            if ($identityIds.Count) {
                Assert-Replay (@($saved.Before.identity.userAssignedIdentities.PSObject.Properties).Count -eq 2) '複数のUserAssignedキーを保存'
                foreach ($identityId in $identityIds) {
                    Assert-Replay ($identityId -in $saved.Before.identity.userAssignedIdentities.PSObject.Properties.Name) 'UserAssignedのリソースIDを保持'
                    Assert-Replay (@($saved.Before.identity.userAssignedIdentities.$identityId.PSObject.Properties).Count -eq 0) 'UserAssignedの採番済みID値を除去'
                }
            }
            else {
                Assert-Replay (-not $saved.Before.identity.userAssignedIdentities) 'UserAssignedなしでも余分なキーを作らない'
            }
            Invoke-ReplayStep verify
            Invoke-ReplayStep delete
            Invoke-ReplayStep rollback
            $restored = $global:ProceduralFixture.Resources[$ids.Dcr].identity
            Assert-Replay ($restored.type -ceq $identityType) '切戻し後もidentity.typeを維持'
            if ($identityIds.Count) {
                Assert-Replay (@($restored.userAssignedIdentities.PSObject.Properties).Count -eq 2) '切戻しでUserAssignedキーを欠落させない'
                foreach ($identityId in $identityIds) {
                    Assert-Replay ($identityId -in $restored.userAssignedIdentities.PSObject.Properties.Name) '切戻し後も元のUserAssignedリソースID'
                }
            }
            foreach ($write in @($global:ProceduralFixture.Writes | Where-Object { $_.Method -eq 'PUT' -and $_.Id -eq $ids.Dcr })) {
                Assert-Replay ($write.Body.identity.type -ceq $identityType) '作成・復元のPUTともidentity.typeを維持'
                Assert-Replay ('principalId' -notin $write.Body.identity.PSObject.Properties.Name -and 'tenantId' -notin $write.Body.identity.PSObject.Properties.Name) 'PUTへ読取り専用のシステムIDを送らない'
                foreach ($identityId in $identityIds) {
                    Assert-Replay (@($write.Body.identity.userAssignedIdentities.$identityId.PSObject.Properties).Count -eq 0) 'PUTへUserAssignedの読取り専用値を送らない'
                }
            }
        }
    }
    Invoke-ReplayCase '西日本だけに旧設定があっても、新LAW自身用の東日本Storageを事前確認して作る' {
        foreach ($item in $global:ProceduralFixture.Inventory) {
            $item.location = 'japanwest'
        }
        $global:ProceduralFixture.UnavailableNames = @('stjpe1111')
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '新LAW用のStorage名が使用済みなら変更を始めない'
        $results = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'precheck_results.csv'))
        Assert-Replay (@($results | Where-Object { $_.Result -eq 'NG' -and $_.Reason -like '*stjpe1111*' }).Count -eq 1) '旧対象がない東日本の名前も事前確認する'
        $global:ProceduralFixture.UnavailableNames = @()
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        foreach ($record in $records) {
            $subscription = $record.Target.SubscriptionId
            $ids = Get-FixtureIds $subscription
            $storages = @($record.Destinations | Where-Object Kind -eq 'Storage')
            Assert-Replay ($storages.Count -eq 2 -and (($storages.Body.location | Sort-Object) -join ',') -eq 'japaneast,japanwest') '旧対象用の西日本と新LAW用の東日本のStorageを用意する'
            $selfId = "$($ids.Workspace)/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
            $self = @($record.NewSettings | Where-Object Id -eq $selfId)
            Assert-Replay ($self.Count -eq 1 -and $self[0].Body.properties.storageAccountId -eq $ids.Storage) '新LAW自身は東日本のStorageへ送る'
            $properties = $self[0].Body.properties
            $audit = @($properties.logs | Where-Object categoryGroup -eq 'audit')
            Assert-Replay (@($properties.logs).Count -eq 2 -and $audit.Count -eq 1 -and $audit[0].enabled -eq $false) 'Azureが返す無効のauditも作成値へ明示する'
            Assert-Replay (@($properties.logs | Where-Object { 'category' -notin $_.PSObject.Properties.Name -or $null -ne $_.category }).Count -eq 0) 'グループ指定のログはcategoryをnullで明示する'
            Assert-Replay (@((@($properties.logs) + @($properties.metrics)) | Where-Object { $_.retentionPolicy.enabled -ne $false -or $_.retentionPolicy.days -ne 0 }).Count -eq 0) 'ログとメトリックのretentionPolicyは無効・0日で明示する'
            $ordinary = @($record.NewSettings | Where-Object { $_.Kind -eq 'Diagnostic' -and $_.Id -ne $selfId -and $_.Id -notlike "$($ids.Dcr)/*" })
            Assert-Replay ($ordinary.Count -eq 1 -and $ordinary[0].Body.properties.storageAccountId -like '*/stjpw*') '西日本の旧対象は西日本のStorageへ送る'
            $firstBackup = @($global:ProceduralFixture.BackupWitnesses | Where-Object { $_.Target.SubscriptionId -eq $subscription })[0]
            Assert-Replay (@($firstBackup.NewSettings | Where-Object Id -eq $selfId).Count -eq 1) '最初のAzure変更前に新LAW自身の診断もJSONへ保存する'
            $writes = @($global:ProceduralFixture.Writes | Where-Object { $_.Id -like "/subscriptions/$subscription/*" })
            Assert-Replay (@($writes | Select-Object -First 3 | Where-Object { $_.Id -like '*/policyExemptions/*' }).Count -eq 3) '保存先の作成前に3つのポリシー適用除外を作る'
        }
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        foreach ($record in $records) {
            $selfId = "$($record.Target.WorkspaceId)/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($selfId)) '切り戻しで新LAW自身の診断を削除する'
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($record.Target.WorkspaceId)) '切り戻しでも新LAWを残す'
        }
    }
    foreach ($selfKind in @('LAW', 'DCR')) {
        $vmDestination = if ($selfKind -eq 'DCR') { 'Log' } else { 'None' }
        Invoke-ReplayCase "$selfKind 自身の診断の欠落は再開で補い、値の違いは削除前に停止する" -Diagnostic 'Log' -Vm $vmDestination -Body {
            Invoke-ReplayStep copy
            $records = @(Get-FixtureRecords)
            $record = $records[0]
            $selfParent = if ($selfKind -eq 'DCR') { (Get-FixtureIds $record.Target.SubscriptionId).Dcr } else { $record.Target.WorkspaceId }
            $selfType = if ($selfKind -eq 'DCR') { 'Microsoft.Insights/dataCollectionRules' } else { 'Microsoft.OperationalInsights/workspaces' }
            $selfId = "$selfParent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
            $self = @($record.NewSettings | Where-Object Id -eq $selfId)[0]
            Assert-Replay ($self.Body.properties.workspaceId -eq $record.Target.WorkspaceId) 'Log指定なら新LAWへ送る'
            $recordPath = Join-Path $global:ProceduralFixture.Repository "records/dev/$($record.Target.SubscriptionId).json"
            $recordHash = (Get-FileHash $recordPath).Hash
            $recordBytes = [IO.File]::ReadAllBytes($recordPath)
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $selfParent; type = $selfType; location = 'japaneast' }
            $withoutSelf = Copy-FixtureValue $record
            $withoutSelf.NewSettings = @($withoutSelf.NewSettings | Where-Object Id -ne $selfId)
            $withoutSelf | ConvertTo-Json -Depth 40 | Set-Content $recordPath -Encoding UTF8
            Reset-Observation
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '記録にない自身と同名の診断設定を上書きしない'
            $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'copy_failures.csv'))
            Assert-Replay (@($failures | Where-Object { $_.Reason -like '*診断設定名が使用済み*' }).Count -eq 1) '対象リソースに旧送信設定がなくても同名を確認する'
            [IO.File]::WriteAllBytes($recordPath, $recordBytes)
            $global:ProceduralFixture.Resources.Remove($selfId)
            foreach ($number in 1..5) {
                Add-FixtureDiagnostic $selfParent "occupied-$number" '/unrelated-workspace'
            }
            Reset-Observation
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '対象リソースの診断設定が5件あれば作成を始めない'
            $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'copy_failures.csv'))
            Assert-Replay (@($failures | Where-Object { $_.Reason -like '*空き枠*' }).Count -eq 1) '対象リソースに旧送信設定がなくても診断設定の枠を確認する'
            foreach ($number in 1..5) {
                $global:ProceduralFixture.Resources.Remove("$selfParent/providers/Microsoft.Insights/diagnosticSettings/occupied-$number")
            }
            $global:ProceduralFixture.Failures["PUT $selfId"] = 4
            Reset-Observation
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($selfId)) '自身の診断の作成失敗を未完了のまま残す'
            Reset-Observation
            Invoke-ReplayStep verify -ExpectFailure
            Invoke-ReplayStep delete -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '自身の診断がなければ旧設定の削除を始めない'
            Invoke-ReplayStep copy
            $puts = @($global:ProceduralFixture.Writes | Where-Object Method -eq 'PUT')
            Assert-Replay ($puts.Count -eq 1 -and $puts[0].Id -eq $selfId) '再実行では不足した自身の診断だけを作る'
            Assert-Replay ((Get-FileHash $recordPath).Hash -eq $recordHash) '不足を補っても最初の作業記録を変えない'
            $global:ProceduralFixture.Resources[$selfId].properties.logs[0].enabled = $false
            Reset-Observation
            Invoke-ReplayStep copy -ExpectFailure
            Invoke-ReplayStep verify -ExpectFailure
            Invoke-ReplayStep delete -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '自身の診断の値が違う場合は上書きも旧設定の削除もしない'
            foreach ($old in $records.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '自身の診断の不一致でも旧設定を残す'
            }
            Add-FixtureResource $selfId $self.Body
            Invoke-ReplayStep delete
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($selfId)) '旧設定の削除後も対象リソース自身の診断を残す'
            Invoke-ReplayStep rollback
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($selfId)) '切り戻しで自身の診断を削除する'
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($selfParent)) '自身の診断を戻しても対象リソース本体は残す'
            foreach ($old in $records.OldSettings) {
                Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($old.Id)) '削除済みの旧設定も切り戻しで復元する'
            }
        }
    }
    foreach ($selfKind in @('LAW', 'DCR')) {
        $vmDestination = if ($selfKind -eq 'DCR') { 'Log' } else { 'None' }
        Invoke-ReplayCase "$selfKind に旧ポリシーの診断が追加されても、自身の新診断を二重に作らない" -NoSources:($selfKind -eq 'LAW') -Vm $vmDestination -Body {
            $oldDcrId = $global:ProceduralFixture.OldDcrIds[0]
            Add-FixtureDiagnostic $oldDcrId 'kept-old-dcr' '/unrelated-workspace'
            $oldDcrSelfId = "$oldDcrId/providers/Microsoft.Insights/diagnosticSettings/kept-old-dcr"
            $oldDcrBefore = ConvertTo-Json $global:ProceduralFixture.Resources[$oldDcrSelfId] -Depth 30 -Compress
            Invoke-ReplayStep copy
            Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -like "$oldDcrId/*" }).Count -eq 0) '初回作成でも旧DCR配下へ診断は追加しない'
            $record = @(Get-FixtureRecords)[0]
            $selfParent = if ($selfKind -eq 'DCR') { (Get-FixtureIds $record.Target.SubscriptionId).Dcr } else { $record.Target.WorkspaceId }
            $selfType = if ($selfKind -eq 'DCR') { 'Microsoft.Insights/dataCollectionRules' } else { 'Microsoft.OperationalInsights/workspaces' }
            $selfId = "$selfParent/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
            $policyId = "$selfParent/providers/Microsoft.Insights/diagnosticSettings/old-policy"
            $unrelatedId = "$selfParent/providers/Microsoft.Insights/diagnosticSettings/unrelated"
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $selfParent; type = $selfType; location = 'japaneast' }
            Add-FixtureDiagnostic $selfParent 'old-policy'
            Add-FixtureDiagnostic $selfParent 'unrelated' '/unrelated-workspace'
            $unrelatedBefore = ConvertTo-Json $global:ProceduralFixture.Resources[$unrelatedId] -Depth 30 -Compress
            Reset-Observation
            Invoke-ReplayStep copy
            $updated = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $record.Target.SubscriptionId })[0]
            Assert-Replay (@($updated.NewSettings | Where-Object Id -eq $selfId).Count -eq 1) '旧診断の複製候補と自身の候補が重なっても1件だけ記録する'
            Assert-Replay (@($updated.OldSettings | Where-Object Id -eq $policyId).Count -eq 1) '追加された旧ポリシーの診断は復元用に保存する'
            $properties = $global:ProceduralFixture.Resources[$selfId].properties
            Assert-Replay ($properties.logs[0].categoryGroup -eq 'allLogs' -and @($properties.metrics | Where-Object enabled).Count -eq 0) '対象リソース自身は旧ポリシーの収集項目に置き換えずallLogsを使う'
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '一致済みの自身の診断を再作成しない'
            Invoke-ReplayStep verify
            Invoke-ReplayStep delete
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($policyId)) '指定ワークスペース宛ての旧ポリシー診断を削除する'
            Invoke-ReplayStep rollback
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($policyId)) '切り戻しで旧ポリシーの診断を復元する'
            Assert-Replay (-not $global:ProceduralFixture.Resources.ContainsKey($selfId)) '切り戻しで今回作った自身の診断を解除する'
            Assert-Replay ((ConvertTo-Json $global:ProceduralFixture.Resources[$unrelatedId] -Depth 30 -Compress) -ceq $unrelatedBefore) '指定外の診断設定は収集項目も送信先も変更しない'
            Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Id -eq $unrelatedId).Count -eq 0) '指定外の診断設定へ書き込まない'
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($selfParent)) '保存先の新LAWは残す'
            Assert-Replay ((ConvertTo-Json $global:ProceduralFixture.Resources[$oldDcrSelfId] -Depth 30 -Compress) -ceq $oldDcrBefore) '旧DCR自身の診断は変更しない'
            Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -like "$oldDcrId/*" }).Count -eq 0) '旧DCRへ自身の新診断は作らない'
        }
    }
    Invoke-ReplayCase '既存RG・LAW・Storageの地域が違う場合は、Azure変更前に停止する' {
        foreach ($kind in @('Group', 'Workspace', 'Storage')) {
            Reset-Fixture
            foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
                $ids = Get-FixtureIds $subscription
                Add-FixtureResource $ids.Group @{ location = 'japaneast'; properties = @{} }
                Add-FixtureResource $ids.$kind @{ location = 'japanwest'; properties = @{} }
            }
            $beforeResources = ConvertTo-Json $global:ProceduralFixture.Resources -Depth 30 -Compress
            Invoke-ReplayStep precheck -ExpectFailure
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) "$kind の地域相違なら全Subで書込み0"
            Assert-Replay ((ConvertTo-Json $global:ProceduralFixture.Resources -Depth 30 -Compress) -ceq $beforeResources) "$kind の既存設定を保持する"
            Assert-Replay (@(Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev') -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0) "$kind の地域相違なら変更前記録を保存しない"
        }
    }
    Invoke-ReplayCase '再利用Storage本体と子サービスの診断を同じStorage自身へ送る指定は事前停止する' -NoSources -Vm 'None' -Body {
        foreach ($scope in @('', '/blobServices/default')) {
            Reset-Fixture -NoSources -Vm 'None'
            foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
                $ids = Get-FixtureIds $subscription
                Add-FixtureResource $ids.Group @{ location = 'japaneast'; properties = @{} }
                Add-FixtureResource $ids.Storage @{ location = 'japaneast'; kind = 'StorageV2'; properties = @{} }
                $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $ids.Storage; type = 'Microsoft.Storage/storageAccounts'; kind = 'StorageV2'; location = 'japaneast' }
                Add-FixtureDiagnostic "$($ids.Storage)$scope"
            }
            Invoke-ReplayStep precheck -ExpectFailure
            Invoke-ReplayStep copy -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'Storage自身へ戻る診断設定は1件も作らない'
            $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'copy_failures.csv'))
            Assert-Replay ($failures.Count -eq 2 -and @($failures | Where-Object { $_.Reason -notlike '*同じStorageへ送信できません*' }).Count -eq 0) 'Storage本体と子サービスの両方で理由を報告する'
        }
    }
    Invoke-ReplayCase 'Storageの事前登録は名前確認より前に行い、後段NGでも登録を保持する' {
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $provider = "/subscriptions/$subscription/providers/Microsoft.Storage"
            $global:ProceduralFixture.UnregisteredProviders[$provider] = 'NotRegistered'
            $global:ProceduralFixture.ProviderPendingReads[$provider] = 6
            $parent = "/subscriptions/$subscription/resourceGroups/rg-source/providers/Microsoft.Test/widgets/west"
            $global:ProceduralFixture.Inventory += [pscustomobject]@{ id = $parent; type = 'Microsoft.Test/widgets'; location = 'japanwest' }
            Add-FixtureDiagnostic $parent
        }
        $beforeResources = ConvertTo-Json $global:ProceduralFixture.Resources -Depth 30 -Compress
        . (Join-Path $global:ProceduralFixture.Repository 'common.ps1')
        foreach ($target in $targets) {
            $subscriptionId = $target.SubscriptionId
            $oldPlan = Get-MigrationPlan -Target $target -OnlyOldSettings
            Assert-Replay (-not $oldPlan.ContainsKey('Discovery')) '旧設定だけの取得では保存先の作成計画を作らない'
        }
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'Storage指定あり・未登録でも旧設定の取得で登録しない'
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -match '/providers/Microsoft\.Storage(/register)?$').Count -eq 0) '旧設定だけの取得ではStorageの登録状態も調べない'
        Reset-Observation
        $global:ProceduralFixture.ClockStep = 60
        $global:ProceduralFixture.UnavailableNames = @('stjpe1111')
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 2 -and @($global:ProceduralFixture.Writes | Where-Object { $_.Method -ne 'POST' -or $_.Id -notlike '*/Microsoft.Storage/register' }).Count -eq 0) '事前確認で許可する書込みは各SubのStorage利用登録だけ'
        Assert-Replay ((ConvertTo-Json $global:ProceduralFixture.Resources -Depth 30 -Compress) -ceq $beforeResources) '後段NGでも既存リソース・旧設定を変更しない'
        Assert-Replay (@(Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev') -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0) '事前確認は変更前記録を作らない'
        Assert-Replay (-not $global:ProceduralFixture.WriteBeforeBackup) 'Storage登録以外の記録前変更を許可しない'
        Assert-Replay ($global:ProceduralFixture.ClockOffset -gt 300) '5分を超える登録待機でも途中で打ち切らない'
        $results = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'precheck_results.csv'))
        Assert-Replay (@($results | Where-Object Result -eq 'NG').Count -eq 1) '名前使用済みのSubだけをNGにする'
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $provider = "/subscriptions/$subscription/providers/Microsoft.Storage"
            $requests = @($global:ProceduralFixture.Requests | Where-Object { $_.Id -like "/subscriptions/$subscription/*" })
            $registerIndex = [Array]::IndexOf(@($requests.Id), "$provider/register")
            $nameIndex = [Array]::IndexOf(@($requests.Id), "$provider/checkNameAvailability")
            Assert-Replay ($registerIndex -ge 0 -and $nameIndex -gt $registerIndex) '利用登録が完了してから名前を確認する'
            Assert-Replay (@($requests | Where-Object Id -eq "$provider/register").Count -eq 1) '複数地域でも同じSubの登録要求は1回だけ'
            Assert-Replay ($global:ProceduralFixture.UnregisteredProviders[$provider] -eq 'Registered' -and $global:ProceduralFixture.ProviderPendingReads[$provider] -eq 0) '後段NGのSubも登録完了状態を保持する'
        }
        $global:ProceduralFixture.UnavailableNames = @()
        Reset-Observation
        Invoke-ReplayStep precheck
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '登録済みの再確認ではAzureを書き換えない'
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $provider = "/subscriptions/$subscription/providers/Microsoft.Storage"
            Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Method -eq 'GET' -and $_.Id -eq $provider }).Count -eq 1) '登録済み状態は同じSubで1回だけ確認する'
            Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -eq "$provider/checkNameAvailability").Count -eq 2) '登録後は東日本・西日本の両方の名前を確認する'
        }
        Invoke-ReplayStep copy
        Reset-Observation
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Id -like '*/Microsoft.Storage/register' -or $_.Id -like '*/Microsoft.Storage/unregister' }).Count -eq 0) '確認・削除・切り戻しでStorage利用登録を変更しない'
        Assert-Replay (@($global:ProceduralFixture.UnregisteredProviders.Values | Where-Object { $_ -ne 'Registered' }).Count -eq 0) '切り戻し後もStorage利用登録を残す'
    }
    Invoke-ReplayCase 'Storageの事前登録が進行中なら再要求せず完了を待つ' {
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $provider = "/subscriptions/$subscription/providers/Microsoft.Storage"
            $global:ProceduralFixture.UnregisteredProviders[$provider] = 'Registering'
            $global:ProceduralFixture.ProviderPendingReads[$provider] = 6
        }
        $global:ProceduralFixture.ClockStep = 60
        Invoke-ReplayStep precheck
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'Registeringでは重複した登録POSTを送らない'
        Assert-Replay ($global:ProceduralFixture.ClockOffset -gt 300) '登録中は5分後もRegisteredになるまで待つ'
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $provider = "/subscriptions/$subscription/providers/Microsoft.Storage"
            Assert-Replay ($global:ProceduralFixture.UnregisteredProviders[$provider] -eq 'Registered') '既存の登録処理が完了している'
            Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -eq "$provider/checkNameAvailability").Count -eq 1) '登録完了後に名前確認へ進む'
        }
    }
    Invoke-ReplayCase 'Storageの事前登録に失敗した場合と不明な登録状態は名前確認へ進まない' {
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $provider = "/subscriptions/$subscription/providers/Microsoft.Storage"
            $global:ProceduralFixture.UnregisteredProviders[$provider] = 'NotRegistered'
            $global:ProceduralFixture.HttpFailures["POST $provider/register"] = @{ Status = 403; Remaining = 1; Code = 'TEST_STORAGE_REGISTER_DENIED' }
        }
        Invoke-ReplayStep precheck -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '登録が拒否されたら保存先や送信設定を変更しない'
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -like '*/Microsoft.Storage/checkNameAvailability').Count -eq 0) '登録失敗を無視して名前確認しない'
        $results = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'precheck_results.csv'))
        Assert-Replay ($results.Count -eq 2 -and @($results | Where-Object { $_.Result -ne 'NG' -or $_.Reason -notlike '*TEST_STORAGE_REGISTER_DENIED*' }).Count -eq 0) '登録失敗のSubと理由をNGへ残す'
        foreach ($state in @('Unregistering', 'Unknown', '', $null)) {
            Reset-Fixture
            foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
                $global:ProceduralFixture.UnregisteredProviders["/subscriptions/$subscription/providers/Microsoft.Storage"] = $state
            }
            Invoke-ReplayStep precheck -ExpectFailure
            Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '確認できない状態を勝手に登録し直さない'
            Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -like '*/Microsoft.Storage/checkNameAvailability').Count -eq 0) '確認できない状態で名前確認しない'
            Assert-Replay ($global:ProceduralFixture.SleepCalls -eq 0) '不明な状態で無期限に待機しない'
        }
    }
    Invoke-ReplayCase 'Log宛てでもStorage名が必要で、未指定のSubだけを変更前に止める' -Diagnostic 'Log' -Vm 'None' -Body {
        $row = $global:ProceduralFixture.Rows[0]
        $storageName = $row.StorageAccount
        $row.StorageAccount = ''
        Write-FixtureCsv
        Invoke-ReplayStep precheck -ExpectFailure
        $results = Import-Csv (Join-Path $global:ProceduralFixture.Repository 'precheck_results.csv')
        Assert-Replay (@($results | Where-Object { $_.Result -eq 'NG' -and $_.Reason -like '*StorageAccount*' }).Count -eq 1) 'ストレージ名を記入するSubが分かる'
        Invoke-ReplayStep copy -ExpectFailure
        $subscription = $global:ProceduralFixture.Subscriptions[0]
        Assert-Replay (@(Get-FixtureSubscriptionWrites $subscription).Count -eq 0) '名前のないSubには書き込まない'
        $row.StorageAccount = $storageName
        Write-FixtureCsv
        Invoke-ReplayStep copy
        foreach ($sub in $global:ProceduralFixture.Subscriptions) {
            $ids = Get-FixtureIds $sub
            Assert-Replay ($global:ProceduralFixture.Resources.ContainsKey($ids.Workspace) -and $global:ProceduralFixture.Resources.ContainsKey($ids.Storage)) '両SubにLAWとストレージがそろう'
        }
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase 'Storageの事前登録は保存先不要と既存再利用の場合には行わない' -Diagnostic 'None' -Vm 'None' -Body {
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $global:ProceduralFixture.UnregisteredProviders["/subscriptions/$subscription/providers/Microsoft.Storage"] = 'NotRegistered'
        }
        foreach ($row in $global:ProceduralFixture.Rows) {
            $row.StorageAccount = ''
        }
        Write-FixtureCsv
        Invoke-ReplayStep precheck
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) 'ストレージ名が空欄なら事前登録しない'
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -like '*/providers/Microsoft.Storage*').Count -eq 0) '保存先不要ならStorage APIを呼ばない'
        Invoke-ReplayStep copy
        Reset-Observation
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object Id -like '*/providers/Microsoft.Storage*').Count -eq 0) '確認・削除・切り戻しは未登録Storageを登録しない'

        Reset-Fixture -Diagnostic 'None' -Vm 'None'
        Invoke-ReplayStep copy
        Remove-Item (Join-Path $global:ProceduralFixture.Repository 'records/dev') -Recurse -Force
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $global:ProceduralFixture.UnregisteredProviders["/subscriptions/$subscription/providers/Microsoft.Storage"] = 'NotRegistered'
        }
        Reset-Observation
        Invoke-ReplayStep precheck
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '既存Storageを再利用する事前確認では登録しない'
        Assert-Replay (@($global:ProceduralFixture.Requests | Where-Object { $_.Id -like '*/Microsoft.Storage/checkNameAvailability' -or $_.Id -match '/providers/Microsoft\.Storage(/register)?$' }).Count -eq 0) '既存の保存先に名前確認や利用登録は行わない'
        Assert-Replay (@(Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev') -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0) '既存再利用の事前確認でもJSONを保存しない'
    }
    Invoke-ReplayCase 'ZRS非対応のwestusはLRSを使い、再実行でも記録した冗長性を変えない' -Vm 'None' -Body {
        foreach ($resource in $global:ProceduralFixture.Inventory) {
            $resource.location = 'westus'
        }
        foreach ($subscription in $global:ProceduralFixture.Subscriptions) {
            $global:ProceduralFixture.UnregisteredProviders["/subscriptions/$subscription/providers/Microsoft.Storage"] = 'NotRegistered'
        }
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        $recordHashes = @{}
        foreach ($record in $records) {
            $subscription = $record.Target.SubscriptionId
            $storages = @($record.Destinations | Where-Object Kind -eq 'Storage')
            $west = @($storages | Where-Object { $_.Body.location -eq 'westus' })[0]
            $east = @($storages | Where-Object { $_.Body.location -eq 'japaneast' })[0]
            Assert-Replay ($storages.Count -eq 2 -and $west.Body.sku.name -eq 'Standard_LRS' -and $east.Body.sku.name -eq 'Standard_ZRS') '地域ごとに、ZRS対応の東日本はZRS・非対応のwestusはLRSを作る'
            Assert-Replay ($west.Id -like "*/stwus$($subscription.Substring(0, 4))") 'LRSでもjpeだけをwestusの略称へ置き換える'
            Assert-Replay ($global:ProceduralFixture.Resources[$west.Id].sku.name -eq 'Standard_LRS') '作成したwestusのアカウントは記録と同じLRS'
            $properties = $global:ProceduralFixture.Resources[$west.Id].properties
            Assert-Replay ($properties.publicNetworkAccess -eq 'Disabled' -and $properties.allowSharedKeyAccess -eq $false -and $properties.allowBlobPublicAccess -eq $false -and $properties.encryption.requireInfrastructureEncryption -eq $true) 'LRSでも通信・共有キー・匿名公開・暗号化の設定を維持する'
            $source = @($global:ProceduralFixture.Inventory | Where-Object { $_.id -like "/subscriptions/$subscription/*/Microsoft.Test/widgets/*" })[0]
            $settingId = "$($source.id)/providers/Microsoft.Insights/diagnosticSettings/$($global:ProceduralFixture.DiagnosticName)"
            Assert-Replay ($global:ProceduralFixture.Resources[$settingId].properties.storageAccountId -eq $west.Id) 'westusの診断設定は同じ地域のLRSへ送る'
            Assert-Replay (@($global:ProceduralFixture.Writes | Where-Object Id -eq "/subscriptions/$subscription/providers/Microsoft.Storage/register").Count -eq 1) 'precheckを省略したcopyでも、LRSの名前確認前にStorageを1回登録する'
            $recordHashes[$subscription] = (Get-FileHash (Join-Path $global:ProceduralFixture.Repository "records/dev/$subscription.json")).Hash
        }
        $global:ProceduralFixture.ZrsLocations += 'westus'
        Reset-Observation
        Invoke-ReplayStep copy
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '後からwestusがZRS対応になっても、作業中のLRSを変更しない'
        foreach ($record in $records) {
            $west = @($record.Destinations | Where-Object { $_.Kind -eq 'Storage' -and $_.Body.location -eq 'westus' })[0]
            $global:ProceduralFixture.Resources.Remove($west.Id)
        }
        Reset-Observation
        Invoke-ReplayStep copy
        $storageWrites = @($global:ProceduralFixture.Writes | Where-Object Id -match '/Microsoft\.Storage/storageAccounts/[^/]+$')
        Assert-Replay ($storageWrites.Count -eq 2 -and @($storageWrites | Where-Object { $_.Body.sku.name -ne 'Standard_LRS' }).Count -eq 0) '欠落したアカウントを再作成するときも記録したLRSを使う'
        foreach ($record in $records) {
            $recordPath = Join-Path $global:ProceduralFixture.Repository "records/dev/$($record.Target.SubscriptionId).json"
            Assert-Replay ((Get-FileHash $recordPath).Hash -eq $recordHashes[$record.Target.SubscriptionId]) '再開で元の記録を変更しない'
            $west = @($record.Destinations | Where-Object { $_.Kind -eq 'Storage' -and $_.Body.location -eq 'westus' })[0]
            $global:ProceduralFixture.Resources.Remove($west.Id)
        }
        $global:ProceduralFixture.LrsLocations = @('japaneast', 'japanwest', 'canadacentral')
        Reset-Observation
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay ($global:ProceduralFixture.Writes.Count -eq 0) '記録したLRSが使えなければZRSへ変更せず止める'
        $failures = @(Import-Csv (Join-Path $global:ProceduralFixture.Repository 'copy_failures.csv'))
        Assert-Replay ($failures.Count -eq 2 -and @($failures | Where-Object { $_.Reason -notlike '*Standard_LRS*' }).Count -eq 0) '記録した冗長性が使えない理由を報告する'
        $global:ProceduralFixture.LrsLocations += 'westus'
        Invoke-ReplayStep copy
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        foreach ($record in $records) {
            $west = @($record.Destinations | Where-Object { $_.Kind -eq 'Storage' -and $_.Body.location -eq 'westus' })[0]
            Assert-Replay ($global:ProceduralFixture.Resources[$west.Id].sku.name -eq 'Standard_LRS') '切り戻し後も保存先のLRSを残す'
        }
    }
    # --------------------------------------------------
    # VM Insights修正用Automationの変数ExcludedSubscriptionIdsへ、CSVのSub IDを追加・切り戻す。
    # 変数は全Subで共有するため、追加は末尾へ、切り戻しは作業前になかったSub IDだけを外す。
    # --------------------------------------------------
    $preexcluded = '99999999-9999-9999-9999-999999999999'
    foreach ($format in @(
        @{ Name = '空配列'; Value = (ConvertTo-Json -InputObject '[]' -Compress); Initial = @() },
        @{ Name = '空白を含む値'; Value = (ConvertTo-Json -InputObject "[ ""$preexcluded"" ]" -Compress); Initial = @($preexcluded) }
    )) {
        Invoke-ReplayCase "除外一覧が$($format.Name)でも、末尾へ追加し、切り戻しで外す" {
            $fixture = $global:ProceduralFixture
            Set-FixtureExcludedValue $format.Value
            Invoke-ReplayStep precheck
            Invoke-ReplayStep copy
            $excluded = Get-FixtureExcludedIds
            $expectedIds = [string[]](@($format.Initial) + @($fixture.Subscriptions))
            $expectedValue = ConvertTo-Json -InputObject (ConvertTo-Json -InputObject $expectedIds -Compress) -Compress
            Assert-Replay ($excluded.Raw -ceq $expectedValue) '["Sub ID","Sub ID"]の形式で末尾へ追加する'
            Invoke-ReplayStep verify
            Invoke-ReplayStep delete
            Invoke-ReplayStep rollback
            $excluded = Get-FixtureExcludedIds
            Assert-Replay (($excluded.Ids -join ',') -ceq (@($format.Initial) -join ',')) '切り戻しで追加したSub IDだけを外す'
        }
    }
    Invoke-ReplayCase '作業前から除外一覧にあるSub IDは重ねて追加せず、切り戻しでも外さない' {
        $fixture = $global:ProceduralFixture
        $first = $fixture.Subscriptions[0]
        $initialIds = @($first.ToUpperInvariant(), $fixture.PreexcludedId)
        Set-FixtureExcludedValue (ConvertTo-Json -InputObject (ConvertTo-Json -InputObject $initialIds -Compress) -Compress)
        $original = (Get-FixtureExcludedIds).Raw
        Invoke-ReplayStep copy
        Assert-Replay (((Get-FixtureExcludedIds).Ids -join ',') -ceq ((@($initialIds) + $fixture.Subscriptions[1]) -join ',')) '大文字・小文字だけ違う登録済みIDは重複させず、未登録のSubだけを末尾へ追加する'
        Assert-Replay (@($fixture.Writes | Where-Object Id -eq $fixture.ExcludedVariableId).Count -eq 1) '登録済みのSubでは変数を書き換えない'
        $record = @(Get-FixtureRecords | Where-Object { $_.Target.SubscriptionId -eq $first })[0]
        $setting = @($record.NewSettings | Where-Object Kind -eq 'Variable')[0]
        Assert-Replay ($setting.Before -eq $first) '作業前から登録済みだったことを記録する'
        Invoke-ReplayStep verify
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        Assert-Replay ((Get-FixtureExcludedIds).Raw -ceq $original) '作業前からあったIDは切り戻しでも残す'
    }
    Invoke-ReplayCase '除外一覧の変数を読めなければ、copyは記録も変更もしない' {
        $fixture = $global:ProceduralFixture
        Set-FixtureExcludedValue 'not-json'
        Invoke-ReplayStep copy -ExpectFailure
        Assert-Replay ($fixture.Writes.Count -eq 0) '適用除外・保存先・変数のどれも変更しない'
        Assert-Replay (@(Get-ChildItem (Join-Path $fixture.Repository 'records/dev') -Filter '*.json').Count -eq 0) '作業記録も作らない'
    }
    Invoke-ReplayCase '切り戻しは指定Subのぶんだけを外し、作業後にほかで追加されたIDと並び順を残す' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        $other = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        Set-FixtureExcludedValue (ConvertTo-Json -InputObject (ConvertTo-Json -InputObject (@((Get-FixtureExcludedIds).Ids) + $other) -Compress) -Compress)
        Invoke-ReplayStep verify
        Invoke-ReplayStep rollback -SubscriptionIds $fixture.Subscriptions[0]
        Assert-Replay (((Get-FixtureExcludedIds).Ids -join ',') -ceq (@($fixture.PreexcludedId, $fixture.Subscriptions[1], $other) -join ',')) '指定したSubのIDだけを外す'
        Invoke-ReplayStep rollback
        $excluded = Get-FixtureExcludedIds
        Assert-Replay (($excluded.Ids -join ',') -ceq (@($fixture.PreexcludedId, $other) -join ',')) 'ほかで追加されたIDは切り戻しでも残す'
    }
    Invoke-ReplayCase '除外一覧へ追加できなければ、そのSubの保存先を作らず、再実行で続きから追加する' {
        $fixture = $global:ProceduralFixture
        $fixture.HttpFailures["PATCH $($fixture.ExcludedVariableId)"] = @{ Remaining = 2; Status = 403; Code = 'AuthorizationFailed' }
        Invoke-ReplayStep copy -ExpectFailure
        $failures = @(Import-Csv (Join-Path $fixture.Repository 'copy_failures.csv'))
        Assert-Replay ($failures.Count -eq 2 -and @($failures | Where-Object { $_.ResourceId -ne $fixture.ExcludedVariableId -or $_.Reason -notlike '*AuthorizationFailed*' }).Count -eq 0) '両Subで除外一覧の失敗と理由を報告する'
        Assert-Replay (@($fixture.Writes | Where-Object Id -like '*/Microsoft.Storage/storageAccounts/*').Count -eq 0) '除外一覧へ追加できないSubでは保存先を作らない'
        Assert-Replay ((Get-FixtureExcludedIds).Raw -ceq $fixture.OriginalResources.($fixture.ExcludedVariableId).properties.value) '失敗時は除外一覧を変えない'
        Reset-Observation
        Invoke-ReplayStep copy
        Assert-Replay (((Get-FixtureExcludedIds).Ids -join ',') -ceq ((@($fixture.PreexcludedId) + $fixture.Subscriptions) -join ',')) '再実行で除外一覧へ追加する'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase 'copy後に除外一覧から外されたSub IDは削除前にNGとし、copyの再実行で末尾へ戻す' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        $other = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        $changed = @($fixture.Subscriptions[1], $fixture.PreexcludedId, $other)
        Set-FixtureExcludedValue (ConvertTo-Json -InputObject (ConvertTo-Json -InputObject $changed -Compress) -Compress)
        Reset-Observation
        Invoke-ReplayStep delete -ExpectFailure
        Assert-Replay ($fixture.Writes.Count -eq 0) '除外一覧にないSubがあれば、どのSubの旧設定も削除しない'
        $failed = @(Import-Csv (Join-Path $fixture.Repository 'verify_results.csv') | Where-Object Result -eq 'NG')
        Assert-Replay ($failed.Count -eq 1 -and $failed[0].SubscriptionId -eq $fixture.Subscriptions[0] -and $failed[0].ResourceId -eq $fixture.ExcludedVariableId) '外されたSubの除外一覧だけをNGにする'
        Invoke-ReplayStep copy
        Assert-Replay (((Get-FixtureExcludedIds).Ids -join ',') -ceq ((@($changed) + $fixture.Subscriptions[0]) -join ',')) 'ほかの要素の並びを変えずに末尾へ戻す'
        Invoke-ReplayStep verify
    }
    Invoke-ReplayCase 'copy後に移行元のリソースが削除されたら、その設定を対象外にして全工程を進める' {
        $fixture = $global:ProceduralFixture
        $first, $second = $fixture.Subscriptions
        Invoke-ReplayStep copy
        $removedParents = @(
            "/subscriptions/$first/resourceGroups/rg-source/providers/Microsoft.Test/widgets/source",
            "/subscriptions/$second/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachineScaleSets/old-related"
        )
        $records = @(Get-FixtureRecords)
        $onRemoved = { param($Id) @($removedParents | Where-Object { $Id -like "$_/*" }).Count -gt 0 }
        $removedNew = @($records.NewSettings | Where-Object { & $onRemoved $_.Id })
        $keptOld = @($records.OldSettings | Where-Object { -not (& $onRemoved $_.Id) })
        foreach ($parent in $removedParents) {
            Remove-FixtureSource $parent
        }
        Invoke-ReplayStep verify
        $skipped = @(Import-Csv (Join-Path $fixture.Repository 'verify_results.csv') | Where-Object Reason -eq 'リソースが削除されたため対象外')
        Assert-Replay ($removedNew.Count -eq 2 -and $skipped.Count -eq 2 -and @($skipped | Where-Object { $_.Result -ne 'OK' -or $_.ResourceId -notin $removedNew.Id }).Count -eq 0) 'step2は削除されたリソースの新設定だけを対象外にする'
        Invoke-ReplayStep copy
        Assert-Replay ($fixture.ParentDeletedWrites -eq 2) 'step1の再実行は新診断設定と新関連付けの作成失敗を、リソースの削除として扱う'
        Assert-Replay (@($fixture.Resources.Keys | Where-Object { & $onRemoved $_ }).Count -eq 0) 'step1の再実行は削除されたリソースに設定を作らない'
        Invoke-ReplayStep delete
        Assert-Replay (@($keptOld | Where-Object { $fixture.Resources.ContainsKey($_.Id) }).Count -eq 0) 'step3は残っているリソースの旧設定を削除する'
        & (Join-Path $fixture.Repository 'step4_final_check.ps1')
        $final = @(Import-Csv (Join-Path $fixture.Repository 'final_check_results.csv') | Where-Object Reason -eq 'リソースが削除されたため対象外')
        Assert-Replay ($final.Count -eq 2 -and @($final | Where-Object ResourceId -notin $removedNew.Id).Count -eq 0) 'step4も削除されたリソースの新設定だけを対象外にする'
        Invoke-ReplayStep rollback
        Assert-Replay (@($keptOld | Where-Object { -not $fixture.Resources.ContainsKey($_.Id) }).Count -eq 0) '切り戻しは残っているリソースの旧設定を戻す'
        Assert-Replay (@($fixture.Resources.Keys | Where-Object { & $onRemoved $_ }).Count -eq 0) '削除されたリソースには何も戻さない'
    }
    Invoke-ReplayCase 'step3の前に移行元のリソースが削除されても、切り戻しは残りを戻して完了する' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        $parent = "/subscriptions/$($fixture.Subscriptions[0])/resourceGroups/rg-source/providers/Microsoft.Test/widgets/source"
        $records = @(Get-FixtureRecords)
        Remove-FixtureSource $parent
        Invoke-ReplayStep rollback
        Assert-Replay (@($records.OldSettings | Where-Object { $_.Id -notlike "$parent/*" -and -not $fixture.Resources.ContainsKey($_.Id) }).Count -eq 0) '残っているリソースの旧設定を保つ'
        Assert-Replay (@($records.NewSettings | Where-Object { $_.Kind -in 'Diagnostic', 'Association' -and $fixture.Resources.ContainsKey($_.Id) }).Count -eq 0) '新設定を取り消す'
        Assert-Replay (@($fixture.Resources.Keys | Where-Object { $_ -like "$parent/*" }).Count -eq 0) '削除されたリソースには何も戻さない'
    }
    Invoke-ReplayCase 'リソースの診断設定一覧を読めれば、リソース一覧になくても新設定の欠落はNGにする' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        $parent = "/subscriptions/$($fixture.Subscriptions[0])/resourceGroups/rg-source/providers/Microsoft.Test/widgets/source"
        $missing = @(@(Get-FixtureRecords).NewSettings | Where-Object { $_.Id -like "$parent/*" })[0]
        $null = $fixture.Resources.Remove($missing.Id)
        $fixture.Inventory = @($fixture.Inventory | Where-Object id -ne $parent)
        Invoke-ReplayStep verify -ExpectFailure
        $failed = @(Import-Csv (Join-Path $fixture.Repository 'verify_results.csv') | Where-Object Result -eq 'NG')
        Assert-Replay ($failed.Count -eq 1 -and $failed[0].ResourceId -eq $missing.Id) '削除を確かめられない欠落は従来どおりNG'
    }
    Invoke-ReplayCase 'リソース一覧に残っていれば、関連付け一覧が見つからなくても新設定の欠落はNGにする' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        $parent = "/subscriptions/$($fixture.Subscriptions[0])/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/old-related"
        $missing = @(@(Get-FixtureRecords).NewSettings | Where-Object { $_.Id -like "$parent/*" })[0]
        $null = $fixture.Resources.Remove($missing.Id)
        $fixture.HttpFailures["GET $parent/providers/Microsoft.Insights/dataCollectionRuleAssociations"] = @{ Status = 404; Code = 'TEST_LIST_NOT_FOUND'; Remaining = 10 }
        Invoke-ReplayStep verify -ExpectFailure
        $failed = @(Import-Csv (Join-Path $fixture.Repository 'verify_results.csv') | Where-Object Result -eq 'NG')
        Assert-Replay ($failed.Count -eq 1 -and $failed[0].ResourceId -eq $missing.Id) '削除を確かめられない欠落は従来どおりNG'
    }
    Invoke-ReplayCase '切り戻し後の確認: 全工程と切り戻しの後は全件OKで、Azureを変更しない' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        $records = @(Get-FixtureRecords)
        Reset-Observation
        Invoke-ReplayStep rollbackcheck
        Assert-Replay ($fixture.Writes.Count -eq 0) '確認だけでAzureを変更しない'
        $rows = @(Import-Csv (Join-Path $fixture.Repository 'rollback_check_results.csv'))
        Assert-Replay ($rows.Count -eq (@($records.OldSettings).Count + @($records.NewSettings).Count)) '旧設定と新設定を1件ずつ確認する'
        Assert-Replay (@($rows | Where-Object Result -ne 'OK').Count -eq 0) '切り戻し後は全件OK'
        Assert-Replay (@($rows | Where-Object Reason -eq '切り戻しでも残す設定のため対象外').Count -eq @($records.NewSettings | Where-Object KeepOnRollback).Count) '今回作成したDCR本体は比較しない'
    }
    Invoke-ReplayCase '切り戻し後の確認: 切り戻し前は新設定と除外一覧のSub IDをNGにする' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        $records = @(Get-FixtureRecords)
        Invoke-ReplayStep rollbackcheck -ExpectFailure
        $rows = @(Import-Csv (Join-Path $fixture.Repository 'rollback_check_results.csv'))
        $expectedNg = @($records.NewSettings | Where-Object { -not $_.KeepOnRollback -and $_.Kind -in 'Association', 'Diagnostic', 'Exemption', 'Variable' }).Id
        $ng = @($rows | Where-Object Result -eq 'NG')
        Assert-Replay ($ng.Count -eq $expectedNg.Count -and @($ng | Where-Object ResourceId -notin $expectedNg).Count -eq 0) '残っている新設定と除外一覧をNGにする'
        Assert-Replay (@($rows | Where-Object { $_.ResourceId -in $records.OldSettings.Id -and $_.Result -ne 'OK' }).Count -eq 0) '削除前の旧設定はOK'
    }
    Invoke-ReplayCase '切り戻し後の確認: 旧設定の欠落をNGにする' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        Invoke-ReplayStep delete
        Invoke-ReplayStep rollback
        $missing = @(@(Get-FixtureRecords).OldSettings | Where-Object Kind -eq 'Diagnostic')[0]
        $null = $fixture.Resources.Remove($missing.Id)
        Invoke-ReplayStep rollbackcheck -ExpectFailure
        $ng = @(Import-Csv (Join-Path $fixture.Repository 'rollback_check_results.csv') | Where-Object Result -eq 'NG')
        Assert-Replay ($ng.Count -eq 1 -and $ng[0].ResourceId -eq $missing.Id) '欠落した旧設定だけをNGにする'
    }
    Invoke-ReplayCase '切り戻し後の確認: 指定Subだけを確認し、記録にないSubは拒否する' {
        $fixture = $global:ProceduralFixture
        $first, $second = $fixture.Subscriptions
        Invoke-ReplayStep copy
        Invoke-ReplayStep rollback -SubscriptionIds $first
        Invoke-ReplayStep rollbackcheck -SubscriptionIds $first
        $rows = @(Import-Csv (Join-Path $fixture.Repository 'rollback_check_results.csv'))
        Assert-Replay ($rows.Count -gt 0 -and @($rows | Where-Object SubscriptionId -ne $first).Count -eq 0) '指定したSubだけを確認する'
        Invoke-ReplayStep rollbackcheck -ExpectFailure
        $ng = @(Import-Csv (Join-Path $fixture.Repository 'rollback_check_results.csv') | Where-Object Result -eq 'NG')
        Assert-Replay ($ng.Count -gt 0 -and @($ng | Where-Object SubscriptionId -ne $second).Count -eq 0) '戻していないSubだけをNGにする'
        Invoke-ReplayStep rollbackcheck -SubscriptionIds @('33333333-3333-3333-3333-333333333333') -ExpectFailure
    }
    Invoke-ReplayCase '切り戻し後の確認: 作業前から除外一覧にあるSub IDは残っていればOK' {
        $fixture = $global:ProceduralFixture
        $first = $fixture.Subscriptions[0]
        Set-FixtureExcludedValue (ConvertTo-Json -InputObject (ConvertTo-Json -InputObject @($first, $fixture.PreexcludedId) -Compress) -Compress)
        Invoke-ReplayStep copy
        Invoke-ReplayStep rollback
        Invoke-ReplayStep rollbackcheck
        Set-FixtureExcludedValue (ConvertTo-Json -InputObject (ConvertTo-Json -InputObject @($fixture.PreexcludedId) -Compress) -Compress)
        Invoke-ReplayStep rollbackcheck -ExpectFailure
        $ng = @(Import-Csv (Join-Path $fixture.Repository 'rollback_check_results.csv') | Where-Object Result -eq 'NG')
        Assert-Replay ($ng.Count -eq 1 -and $ng[0].SubscriptionId -eq $first -and $ng[0].ResourceId -eq $fixture.ExcludedVariableId) '作業前からあったIDが消えていればNG'
    }
    Invoke-ReplayCase '切り戻し後の確認: 移行元のリソースが削除されていれば対象外にする' {
        $fixture = $global:ProceduralFixture
        Invoke-ReplayStep copy
        $parent = "/subscriptions/$($fixture.Subscriptions[0])/resourceGroups/rg-source/providers/Microsoft.Test/widgets/source"
        $removedOld = @(@(Get-FixtureRecords).OldSettings | Where-Object { $_.Id -like "$parent/*" })
        Remove-FixtureSource $parent
        Invoke-ReplayStep rollback
        Invoke-ReplayStep rollbackcheck
        $skipped = @(Import-Csv (Join-Path $fixture.Repository 'rollback_check_results.csv') | Where-Object Reason -eq 'リソースが削除されたため対象外')
        Assert-Replay ($removedOld.Count -eq 1 -and $skipped.Count -eq 1 -and $skipped[0].ResourceId -eq $removedOld[0].Id) '戻す先のない旧設定だけを対象外にする'
    }
    # --------------------------------------------------
    # 全ファイルの構文と、試験の前後でコードが変わっていないことを確かめる。
    # 実行したケースと判定数を、結果ファイルへまとめる。
    # --------------------------------------------------
    foreach ($name in $sourceFiles) {
        $tokens = $null
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile((Join-Path $Repository $name), [ref]$tokens, [ref]$errors)
        Assert-Replay ($errors.Count -eq 0) "$name の構文"
        Assert-Replay ($sourceHashes[$name] -eq (Get-FileHash (Join-Path $Repository $name) -Algorithm SHA256).Hash) "$name の検証前後不変"
    }
    $result = [pscustomobject]@{
        Result = 'PASS'
        Cases = $cases.ToArray()
        CaseCount = $cases.Count
        Checks = $checks
        AzureRequests = 0
        PowerShellVersion = $PSVersionTable.PSVersion.ToString()
        Hashes = $sourceHashes
        RealParallelRunspaces = $parallelRunspaceIds.Count
        RequestsFromParallelRunspaces = $parallelRequestCount
        MissingCommonStartupCases = $startupCases.ToArray()
    }
    if ($ReportPath) {
        $result | ConvertTo-Json -Depth 20 | Set-Content $ReportPath -Encoding UTF8
    }
    if ($PassThru) {
        $result
    }
    else {
        $result | ConvertTo-Json -Depth 20
    }
}
catch {
    if ($ReportPath) {
        $copyFailurePath = Join-Path $global:ProceduralFixture.Repository 'copy_failures.csv'
        $copyFailures = @(if (Test-Path $copyFailurePath) { Import-Csv $copyFailurePath -Encoding UTF8 })
        [pscustomobject]@{
            Case = $script:activeCase
            Error = $_.Exception.Message
            Position = $_.InvocationInfo.PositionMessage
            Writes = @($global:ProceduralFixture.Writes)
            CopyFailures = $copyFailures
        } | ConvertTo-Json -Depth 30 | Set-Content ($ReportPath + '.failure.json') -Encoding UTF8
    }
    throw
}
finally {
    if (Test-Path $scratch) {
        Remove-Item $scratch -Recurse -Force
    }
    $global:ProceduralFixture = $null
    [ProceduralReplay.SharedFixture]::State = $null
}
