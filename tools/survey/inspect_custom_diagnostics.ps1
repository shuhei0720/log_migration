#Requires -Version 7.0
param(
    [Parameter(Mandatory)][string]$Subscription,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '../../migration/generated')
)

# ---
# 準備：移行スクリプトのcommon.ps1から、移行元のLog Analytics（$targetWorkspaceId）、
# 新しい診断設定の名前（$newDiagnosticSettingName）と、Azureへの要求処理を読み込む。
# CSVは読まない。AzureへはGETだけを送り、設定は変更しない。
# ---
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../migration/common.ps1') -SkipCsv
$typeNames = [ordered]@{
    workspaceId = 'Log Analytics'
    storageAccountId = 'ストレージ'
    eventHubAuthorizationRuleId = 'Event Hub'
    marketplacePartnerId = 'パートナー'
}

# ---
# 1. 指定したサブスクリプションを、IDまたは名前から1つに決める。
# 移行スクリプトと同じaz account listの一覧を使う。
# ---
# 日本語の名前もエスケープ表記で受け取り、JSON読込み時に元の文字へ戻す。
# 式の空白は、PowerShellからaz.cmdへ引用符付きで渡し、括弧の誤解釈を防ぐために必要。
$accounts = az account list --all --query 'to_string( @ )' --output tsv --only-show-errors | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) {
    throw 'サブスクリプション一覧を取得できません。'
}
$account = @($accounts | Where-Object { $_.id -eq $Subscription.Trim() -or $_.name -eq $Subscription.Trim() })
if ($account.Count -ne 1) {
    throw "サブスクリプションを一意に特定できません: $Subscription"
}
$subscriptionId = $account[0].id

# ---
# 2. 診断設定を調べるリソースを、移行スクリプトと同じ範囲で集める。
# 通常の一覧に出ないストレージの子サービスとRedis Enterpriseの子データベースも加える。
# ---
$resourceIds = @()
$resourcePage = "https://management.azure.com/subscriptions/$subscriptionId/resources?api-version=2021-04-01"
while ($resourcePage) {
    $page = Invoke-ArmRequest -ResourceId $resourcePage
    foreach ($resource in $page.value) {
        $resourceIds += $resource.id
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
                foreach ($database in $databases.value) {
                    $resourceIds += $database.id
                }
                $databasePage = $databases.nextLink
            }
        }
    }
    $resourcePage = $page.nextLink
}

# ---
# 3. 各リソースの診断設定を並列で読む。
# 診断非対応のリソースは飛ばす。読めなかったリソースは記録し、ほかのリソースは調べ続ける。
# ---
$accessToken = $script:accessToken
$listedSettings = @($resourceIds | ForEach-Object -Parallel {
    $result = @{ ResourceId = $_; Settings = @(); Error = '' }
    try {
        # 並列処理でもAPIを呼べるよう、共通関数とこのサブスクリプションのトークンを用意する。
        . $using:commonScript -SkipCsv
        $subscriptionId = $using:subscriptionId
        $script:accessToken = $using:accessToken
        $script:tokenSubscription = $subscriptionId
        $result.Settings = @((Invoke-ArmRequest -ResourceId "$($_)$diagnosticPath" -ApiVersion $apiVersions.Diagnostic).value)
    }
    catch {
        if (($_.Exception.Message + $_.ErrorDetails.Message) -notmatch 'ResourceTypeNotSupported') {
            $result.Error = $_.Exception.Message
        }
    }
    $result
} -ThrottleLimit $parallelLimit)

# ---
# 4. 移行元のLog Analyticsへ送る診断設定（旧設定）があるリソースを移行対象とし、独自の診断設定を数える。
# 独自の診断設定は、旧設定と、移行で作る新しい診断設定（$newDiagnosticSettingName）以外の診断設定。
# 1つのリソースが複数の種類へ送っていれば、種類ごとに1件ずつ数える。
# ---
$targetCount = 0
$customCount = 0
$typeCounts = [ordered]@{}
foreach ($typeName in $typeNames.Values) {
    $typeCounts[$typeName] = 0
}
$noCustomIds = @()
foreach ($listed in $listedSettings) {
    if (-not @($listed.Settings | Where-Object { $_.properties.workspaceId -eq $targetWorkspaceId }).Count) {
        continue
    }
    $targetCount++
    $customSettings = @($listed.Settings | Where-Object { $_.properties.workspaceId -ne $targetWorkspaceId -and $_.name -ne $newDiagnosticSettingName })
    if (-not $customSettings.Count) {
        $noCustomIds += $listed.ResourceId
        continue
    }
    $customCount++
    foreach ($property in $typeNames.Keys) {
        if (@($customSettings | Where-Object { $_.properties.$property }).Count) {
            $typeCounts[$typeNames[$property]]++
        }
    }
}

# ---
# 5. 件数と割合を表示し、独自の診断設定がないリソースの一覧をCSVへ書き出す。
# 割合の分母は移行対象のリソース数。読めなかったリソースは分母に含めず、警告する。
# ---
Write-Host "サブスクリプション: $($account[0].name) ($subscriptionId)"
Write-Host "移行対象のリソース: ${targetCount}件（割合の分母）"
$lines = [ordered]@{ '独自の診断設定があるリソース' = $customCount }
foreach ($typeName in $typeCounts.Keys) {
    $lines["  うち${typeName}へ送る"] = $typeCounts[$typeName]
}
foreach ($label in $lines.Keys) {
    $ratio = '-'
    if ($targetCount) {
        $ratio = '{0:0.0}%' -f (100 * $lines[$label] / $targetCount)
    }
    Write-Host "${label}: $($lines[$label])件 ($ratio)"
}
$null = New-Item $OutputDirectory -ItemType Directory -Force
$path = Join-Path $OutputDirectory "no_custom_diagnostics_$subscriptionId.csv"
if ($noCustomIds.Count) {
    $noCustomIds | Sort-Object | ForEach-Object { [pscustomobject]@{ ResourceId = $_ } } | Export-Csv $path -Encoding utf8BOM
}
else {
    # 0件でも、見出しを残す。
    '"ResourceId"' | Set-Content $path -Encoding utf8BOM
}
Write-Host "独自の診断設定がないリソース: $($noCustomIds.Count)件 -> $path"
$failed = @($listedSettings | Where-Object Error)
foreach ($item in $failed) {
    Write-Warning "診断設定を読めませんでした: $($item.ResourceId) / $($item.Error)"
}
if ($failed.Count) {
    Write-Warning "読めなかったリソースが$($failed.Count)件あります。上の件数と割合には含めていません。"
}
