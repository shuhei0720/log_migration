#Requires -Version 7.0
param(
    [Parameter(Mandatory)][ValidateSet('Remove', 'Delete', 'Restore', 'Check')][string]$Action,
    # 作業するサブスクリプションのID。複数は'Sub ID 1', 'Sub ID 2'のように指定する。
    [Parameter(Mandatory)][string[]]$SubscriptionIds,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'results')
)

# ---
# 設定：環境ごとの移行元のLog Analytics・旧DCR・ポリシー割り当て。移行スクリプト（common.ps1）と同じ値。利用者は変更しない。
# どの環境かは、サブスクリプション名に入った環境名（prod・stg・dev。devはsandの場合もある）から判断する。
# ---
$environmentSettings = @{
    prod = @{
        WorkspaceId = '/subscriptions/7f043232-66a7-4d79-a660-fcb22d1644d0/resourcegroups/rg-hub-prod-resource-01/providers/microsoft.operationalinsights/workspaces/log-hub-prod-collection-01'
        HubSubscriptionId = '7f043232-66a7-4d79-a660-fcb22d1644d0'
        ResourceGroup = 'rg-hub-prod-resource-01'
        DcrNames = @('dcr-hub-prod-vmInsights-01', 'logrule-hub-prod-vm-01')
        Assignments = @('6d924f0fa7a04145a1a00741', '71c38b62acf0433eb459b65b', '8dbf4e4a9a164f62969dc0ec')
    }
    stg = @{
        WorkspaceId = '/subscriptions/40c16c7d-02f5-4529-ba94-8b754ccdb03e/resourcegroups/rg-hub-stg-resource-01/providers/microsoft.operationalinsights/workspaces/log-hub-stg-collection-01'
        HubSubscriptionId = '40c16c7d-02f5-4529-ba94-8b754ccdb03e'
        ResourceGroup = 'rg-hub-stg-resource-01'
        DcrNames = @('dcr-hub-stg-vmInsights-01', 'logrule-hub-stg-vm-01')
        Assignments = @('c0ddff1ad793418fb57fa3eb', '4ad819eb50c447a8a80b6c90', '75e82ef79a3447c3acab3d83')
    }
    dev = @{
        WorkspaceId = '/subscriptions/43fc6c39-e53d-449d-9871-6d66f95ed2f3/resourcegroups/rg-hub-sand-resource-01/providers/microsoft.operationalinsights/workspaces/log-hub-sand-collection-01'
        HubSubscriptionId = '43fc6c39-e53d-449d-9871-6d66f95ed2f3'
        ResourceGroup = 'rg-hub-sand-resource-01'
        DcrNames = @('dcr-hub-sand-vmInsights-01', 'logrule-hub-sand-vm-01')
        Assignments = @('f6f0b49f9bd34e8fbb2c0304', '17fb86c1d07349769ff9b1a4', '0073f42c7cba4eef8454e06e')
    }
}

# ---
# 準備：このファイルだけで動く。targets.csvは使わない。
# ハブの権限がなくても動くよう、旧設定はハブの旧DCRではなく、サブスクリプションの中から探す。
#   旧診断設定：リソース（ストレージの子サービス、Redisの子データベースを含む）の診断設定のうち、送信先が移行元のLog Analyticsのもの
#   旧DCRの関連付け：VM・VMSS・Arcのマシンの関連付けのうち、参照先が旧DCRのもの
# 記録はこのフォルダのrecords/<Sub ID>.jsonに置く。外したロックと、削除した旧設定の値を残す。
# ロックをすべて戻したら、記録をrecords/restored/へ移す。
# Cloud Shellはセッションが切れるとファイルが消えるため、記録をowner_cleanup_records.zipにまとめ、利用者がダウンロードしておく。
# 記録が消えた場合は、このファイルと同じ場所へアップロードしたzipから読み込む。ブラウザーが付けた名前（owner_cleanup_records (1).zipなど）のままでよい。
# ---
$ErrorActionPreference = 'Stop'
# Azure CLIとの間で日本語の設定名が文字化けしないよう、入出力をUTF-8にそろえる。
$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$env:PYTHONIOENCODING = 'utf-8'
$recordDirectory = Join-Path $PSScriptRoot 'records'
$recordArchive = Join-Path $PSScriptRoot 'owner_cleanup_records.zip'
$parallelLimit = 5
$diagnosticPath = '/providers/Microsoft.Insights/diagnosticSettings'
$associationPath = '/providers/Microsoft.Insights/dataCollectionRuleAssociations'
$lockApiVersion = '2020-05-01'
$machineTypes = @('Microsoft.Compute/virtualMachines', 'Microsoft.Compute/virtualMachineScaleSets', 'Microsoft.HybridCompute/machines')

# ---
# 関数：移行スクリプト（common.ps1）と同じ、Azureへの要求、設定値の比較、設定値の取り出し。
# ---
function Invoke-ArmRequest {
    <#
    .SYNOPSIS
    Azureへリソースの取得・作成・更新・削除を要求する。
    .DESCRIPTION
    リソースIDまたはURLと、取得・作成・更新・削除の操作を受け取り、Azure APIへ送る。
    作成・更新では、Bodyに渡した設定値をJSONにする。認証には$subscriptionIdのトークンを使う。
    一時的な通信・HTTPエラーは最大4回試す。
    Waitを付けると、Azureが作成・更新中の状態を返す間はGETで確認し、完了した結果を返す。
    応答のJSONを項目名と値の組で返し、本文がない場合は$nullを返す。
    再試行できないエラー、4回目でも解消しないエラー、作成の失敗・中止は呼び出し元へ伝える。
    .PARAMETER ResourceId
    操作するリソースID、またはAPIの版を含む完全なURL。
    Resourceを指定する場合は省略できる。
    .PARAMETER Method
    Getは取得、Putは作成・更新、Patchは一部更新、Deleteは削除、Postは個別操作。
    省略するとGetを使う。
    .PARAMETER Body
    作成・更新する設定値。Resourceにも作成値がある場合は、この引数の値を優先する。
    .PARAMETER ApiVersion
    リソースIDからURLを作るときに使うAPIの版。省略すると2024-03-11を使う。
    Resourceを渡す場合は、記録のAPI版か種類から選ぶ。完全なURLならURL内の版を使う。
    .PARAMETER Optional
    リソースの有無を調べるときに付ける。
    見つからない応答（HTTP 404）をエラーにせず、$nullで返す。省略時はエラーになる。
    .PARAMETER Resource
    作業記録の設定1件。Idは操作先、Kindは設定の種類、Bodyは作成する設定値を表す。
    IdとKindから接続先とAPIの版を選び、Body引数のないPut・Patch・Postでは記録の作成値を送る。
    .PARAMETER Wait
    作成・更新が完了するまで待つときに付ける。
    処理状態がSucceededになるまでGETし、Failed・Canceledならエラーにする。
    .OUTPUTS
    System.Object
    JSON応答を変換した辞書。本文がない場合と、Optionalを付けた404では$null。
    #>
    param($ResourceId, $Method = 'Get', $Body, $ApiVersion = '2024-03-11', [switch]$Optional, $Resource, [switch]$Wait)
    # ---
    # 1. 操作先のURLと、Azureへ送る設定値を決める。
    # ---
    if ($Resource) {
        $ResourceId = $Resource.Id
        $ApiVersion = $Resource.ApiVersion ?? $apiVersions[$Resource.Kind]
        if ($Method -in @('Put', 'Patch', 'Post') -and -not $PSBoundParameters.ContainsKey('Body')) {
            $Body = $Resource.Body
        }
    }
    $uri = $ResourceId
    if (-not $uri.StartsWith('https://')) {
        $uri = "https://management.azure.com${ResourceId}?api-version=$ApiVersion"
    }
    $deleteResponseLost = $false
    # ---
    # 2. 操作するサブスクリプションで認証し、Azureへ要求を送る。
    # 通信失敗や一時的なHTTPエラーでは、この繰り返しで最大4回試す。
    # ---
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        # トークン未取得 or サブ切り替え後 or 期限切れ5分前でないか
        if (-not $script:accessToken -or $script:tokenSubscription -ne $subscriptionId -or
            [long]$script:accessToken.expires_on -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 300) {
            $script:accessToken = az account get-access-token --subscription $subscriptionId --output json --only-show-errors | ConvertFrom-Json -AsHashtable
            if ($LASTEXITCODE -ne 0 -or -not $script:accessToken.accessToken) {
                throw 'Azureの認証情報を取得できません。az loginを確認してください。'
            }
            $script:tokenSubscription = $subscriptionId
        }
        $request = @{
            Uri = $uri
            Method = $Method
            Headers = @{ Authorization = "Bearer $($script:accessToken.accessToken)" }
            ContentType = 'application/json; charset=utf-8'
            TimeoutSec = 300
        }
        if ($null -ne $Body) {
            $request.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $Body -Depth 40))
        }
        # 本文受信の待機時間は、その引数に対応するPowerShellでだけ設定する。
        if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey('OperationTimeoutSeconds')) {
            $request.OperationTimeoutSeconds = 300
        }
        try {
            $response = Invoke-WebRequest @request -SkipHttpErrorCheck
        }
        catch [System.Net.Http.HttpRequestException], [System.IO.IOException], [System.TimeoutException], [System.Threading.Tasks.TaskCanceledException] {
            # 応答を受け取れなかった場合に、通信エラーの原因から再送できるか判断する。
            # DELETEの応答だけを失った場合は、再送時の404を削除完了として扱う。
            $transportError = $_.Exception
            $cause = $transportError.GetBaseException()
            $networkError = [string]$transportError.HttpRequestError
            # タイムアウト・接続切断・名前解決失敗を再送の候補にする。
            # 同じ通信障害でも例外の形が違うため、例外の分類と内部の原因を調べる。
            $retryTransport = $transportError -is [System.TimeoutException] -or
                $transportError.InnerException -is [System.TimeoutException] -or
                $networkError -in @('ConnectionError', 'ResponseEnded', 'NameResolutionError') -or
                ($cause -is [System.Net.Sockets.SocketException] -and [string]$cause.SocketErrorCode -in @('ConnectionAborted', 'ConnectionReset', 'NetworkReset', 'TimedOut', 'HostNotFound', 'TryAgain', 'NoData')) -or
                ($transportError -is [System.Net.Http.HttpRequestException] -and $networkError -in @('', 'Unknown') -and $cause -is [System.IO.IOException])
            # HTTP応答がある場合、利用者が中断した場合、再送対象でない場合、4回目の失敗では再送しない。
            if ($transportError.StatusCode -or $transportError.Response -or
                ($transportError -is [System.Threading.Tasks.TaskCanceledException] -and $transportError.InnerException -isnot [System.TimeoutException]) -or
                -not $retryTransport -or $attempt -eq 3) {
                throw
            }
            if ($Method -eq 'Delete') {
                $deleteResponseLost = $true
            }
            Start-Sleep -Seconds 2
            continue
        }
        # ---
        # 3. Azureの応答から、結果を返すか、待って再確認するかを決める。
        # 作成中はGETで待ち、401は認証し直し、一時的なHTTPエラーは再送する。
        # ---
        $status = [int]$response.StatusCode
        if ($status -lt 400) {
            $result = $response.Content | ConvertFrom-Json -AsHashtable
            if ($Wait -and $result.properties.provisioningState -and $result.properties.provisioningState -ne 'Succeeded') {
                if ($result.properties.provisioningState -in @('Failed', 'Canceled')) {
                    throw "作成・更新に失敗しました: $ResourceId / $($result.properties.provisioningState)"
                }
                $Method = 'Get'
                $Body = $null
                Start-Sleep -Seconds 3
                # 作成中の応答は通信失敗に数えない。回数を戻し、完了まで確認を続ける。
                $attempt = -1
                continue
            }
            return $result
        }
        if ($status -eq 404 -and ($Optional -or $deleteResponseLost)) {
            return $null
        }
        if ($status -eq 401 -and $attempt -lt 3) {
            $script:accessToken = $null
            continue
        }
        if ($status -in @(408, 429, 500, 502, 503, 504) -and $attempt -lt 3) {
            $delay = 2
            $retryAfter = [string]$response.Headers['Retry-After']
            if ($retryAfter -match '^\d+$') {
                $delay = [Math]::Max($delay, [int]$retryAfter)
            }
            Start-Sleep -Seconds $delay
            continue
        }
        throw "ARM $Method 失敗 ($status): $ResourceId / $($response.Content)"
    }
}

function Test-Configuration {
    <#
    .SYNOPSIS
    二つの設定値を比べ、一致するか調べる。
    .DESCRIPTION
    比べる値をActual、正しいとする値をExpectedで受け取り、一致すれば$trueを返す。
    通常はExpectedにある項目を一つずつ調べ、Actualの同名項目が同じ値か確認する。
    Exactを付けると、ActualにExpected以外の項目が追加されていないことも確認する。
    診断設定・DCR・DCR関連付けは、Azureへ書き込める項目にそろえてから、余分な項目も含めて比べる。
    一覧は並び順を問わず中身と件数を比べる。ライフサイクルは今回のlog-append-1095ルールだけを調べる。
    Kindでリソースの種類を指定した場合は、作成・更新が完了していない応答を不一致にする。
    比較する項目や値が違う場合も$falseを返す。
    .PARAMETER Actual
    Azureから取得した設定値、または作業記録から読み込んだ値。
    .PARAMETER Expected
    正しいとする設定値。作成したい値や、切り戻し先の値を渡す。
    .PARAMETER Kind
    比べる設定の種類。Diagnosticは診断設定、DcrはDCR、AssociationはDCR関連付け。
    Lifecycleは今回の保持ルールを選ぶ。省略すると、渡された値をそのまま比べる。
    .PARAMETER Exact
    期待する項目の一致に加え、余分な項目がないことも確認するときに付ける。
    診断設定・DCR・DCR関連付けでは、指定しなくても有効になる。
    .OUTPUTS
    System.Boolean
    一致すれば$true。項目の不足や値の違いがあれば$false。
    #>
    param($Actual, $Expected, $Kind, [switch]$Exact)
    # ---
    # 1. 比較する項目を決める。作成中なら不一致とし、診断設定・DCR・関連付けは書込み項目にそろえる。
    # Exactでは両方向に比べ、Actualにだけ増えた項目も検出する。
    # ---
    if ($Kind -and $Actual.properties.provisioningState -and $Actual.properties.provisioningState -ne 'Succeeded') {
        return $false
    }
    if ($Kind -in @('Diagnostic', 'Dcr', 'Association')) {
        $Actual = Get-WritableBody $Actual -Kind $Kind
        $Expected = Get-WritableBody $Expected -Kind $Kind
        $Kind = $null
        $Exact = $true
    }
    if ($Exact) {
        return (Test-Configuration $Actual $Expected -Kind $Kind) -and
            (Test-Configuration $Expected $Actual -Kind $Kind)
    }
    if ($Kind -eq 'Lifecycle') {
        $Actual = @($Actual.properties.policy.rules | Where-Object name -eq 'log-append-1095')
        $Expected = @($Expected.properties.policy.rules)
    }
    # ---
    # 2. 値の形に合わせて比べる。一覧は順番を問わず、項目名のある値は項目ごとに調べる。
    # 一覧では一致した値を候補から外し、同じ値が重複していても件数を比べる。
    # ---
    if ($Expected -is [array]) {
        [Collections.ArrayList]$remaining = @($Actual | Where-Object { $null -ne $_ })
        if ($remaining.Count -ne $Expected.Count) {
            return $false
        }
        foreach ($item in $Expected) {
            $matched = $false
            for ($index = 0; $index -lt $remaining.Count; $index++) {
                if (Test-Configuration $remaining[$index] $item) {
                    $remaining.RemoveAt($index)
                    $matched = $true
                    break
                }
            }
            if (-not $matched) {
                return $false
            }
        }
        return $true
    }
    # 項目名がある値は、この関数で各項目を比べる。文字列・数値は最後に直接比べる。
    if ($null -eq $Actual -or $null -eq $Expected) {
        return $null -eq $Actual -and $null -eq $Expected
    }
    if ($Expected -is [Collections.IDictionary]) {
        foreach ($key in $Expected.Keys) {
            if (-not (Test-Configuration $Actual.$key $Expected.$key)) {
                return $false
            }
        }
        return $true
    }
    return $Actual -eq $Expected
}

function Get-WritableBody {
    <#
    .SYNOPSIS
    取得した設定から、保存・再作成・比較に使う設定値を取り出す。
    .DESCRIPTION
    Azureから取得した設定を受け取り、Azureへ送り直すための設定値を取り出す。
    診断設定ではログ・メトリック・送信先、DCR関連付けでは関連付けるDCRや収集エンドポイントのIDを残す。
    DCRでは収集条件・送信先・地域・タグ・マネージドIDを残し、Azureが付けた管理用の値を取り除く。
    診断設定のログ格納方式は、Log Analyticsへ送る設定にだけ含める。
    戻り値は作業記録への保存、設定の比較、切り戻しに使う。入力がなければ$nullを返す。
    作成・更新中の不完全な値を記録しないよう、完了していないリソースはエラーにする。
    .PARAMETER Resource
    Azureから取得した設定、または作業記録の設定値。$nullも渡せる。
    .PARAMETER Kind
    設定の種類。Diagnostic・Dcr・Associationでは、その種類で書き込める項目を取り出す。
    その他の種類では、propertiesから読み取り専用の項目を除く。
    .OUTPUTS
    System.Collections.Hashtable
    取り出した設定値を持つ辞書。入力がなければ$null。
    #>
    param($Resource, $Kind)
    # ---
    # 1. 取得が完了した設定から、Azureへ書き込める項目を取り出す。
    # ---
    if (-not $Resource) {
        return $null
    }
    if ($Resource.properties.provisioningState -and $Resource.properties.provisioningState -ne 'Succeeded') {
        throw 'リソースの作成・更新が完了していません。'
    }
    # DCRは複製したデータから管理用の値を取り除き、受け取ったデータを変えない。
    $copy = $Resource
    if ($Kind -eq 'Dcr') {
        $copy = ConvertTo-Json $Resource -Depth 40 | ConvertFrom-Json -AsHashtable
    }
    $body = @{ properties = @{} }
    $keys = @($copy.properties.Keys)
    if ($Kind -eq 'Diagnostic') {
        $keys = @('logs', 'metrics', 'workspaceId', 'storageAccountId', 'eventHubAuthorizationRuleId', 'eventHubName', 'serviceBusRuleId', 'marketplacePartnerId', 'logAnalyticsDestinationType')
    }
    if ($Kind -eq 'Association') {
        $keys = @('description', 'dataCollectionRuleId', 'dataCollectionEndpointId')
    }
    foreach ($key in $keys) {
        if ($null -ne $copy.properties.$key -and $key -notin @('immutableId', 'provisioningState', 'endpoints', 'metadata', 'ingestionQuotas')) {
            $body.properties[$key] = $copy.properties.$key
        }
    }
    # ---
    # 2. 診断設定とDCRで、作り直すときに必要な項目をそろえる。
    # Log Analyticsの格納方式は、そこへ送信する診断設定だけに残す。
    # ---
    if ($Kind -eq 'Diagnostic' -and $body.properties.workspaceId -and -not $body.properties.logAnalyticsDestinationType) {
        $body.properties.logAnalyticsDestinationType = 'AzureDiagnostics'
    }
    if ($Kind -eq 'Diagnostic' -and -not $body.properties.workspaceId) {
        $body.properties.Remove('logAnalyticsDestinationType')
    }
    # DCRの地域・タグ・マネージドIDは残し、Azureが付けた管理用のIDだけを除く。
    if ($Kind -eq 'Dcr') {
        foreach ($key in @('location', 'kind', 'tags', 'identity')) {
            if ($null -ne $copy.$key) {
                $body[$key] = $copy.$key
            }
        }
        foreach ($destination in $body.properties.destinations.logAnalytics) {
            $destination.Remove('workspaceId')
        }
        foreach ($destination in $body.properties.destinations.monitoringAccounts) {
            $destination.Remove('accountId')
        }
        foreach ($destination in $body.properties.destinations.azureDataExplorer) {
            $destination.Remove('ingestionUri')
        }
        if ($body.identity) {
            $body.identity.Remove('principalId')
            $body.identity.Remove('tenantId')
            if ($body.identity.userAssignedIdentities) {
                foreach ($identityId in @($body.identity.userAssignedIdentities.Keys)) {
                    # ユーザー割り当てマネージドIDは、参照先のリソースIDだけを残して再送する。
                    $body.identity.userAssignedIdentities[$identityId] = @{}
                }
            }
        }
    }
    return $body
}

$results = @()
# 指定したIDが空・重複・Sub IDの形でない場合は、Azureへ問い合わせる前に止める。
if ($SubscriptionIds.Count -eq 0 -or @($SubscriptionIds | Where-Object { $_ -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$' }).Count -or
    @($SubscriptionIds | Sort-Object -Unique).Count -ne $SubscriptionIds.Count) {
    throw 'Sub IDを、重複なく指定してください。'
}
# アップロードしたzipの記録のうち、records/にないものを取り込む。新しいzipから順に読む。
foreach ($archive in @(Get-ChildItem $PSScriptRoot -Filter 'owner_cleanup_records*.zip' -File | Sort-Object LastWriteTimeUtc -Descending)) {
    $extracted = Join-Path $recordDirectory 'upload'
    Expand-Archive $archive.FullName $extracted -Force
    foreach ($file in @(Get-ChildItem $extracted -Filter '*.json' -File)) {
        if (-not (Test-Path (Join-Path $recordDirectory $file.Name))) {
            Move-Item $file.FullName $recordDirectory
        }
    }
    Remove-Item $extracted -Recurse -Force
}
# 並列で読む処理でも同じ関数を使えるよう、このファイルで定義した関数を渡す。
$functions = @{}
foreach ($command in @(Get-ChildItem function: | Where-Object { $_.ScriptBlock.File -eq $PSCommandPath })) {
    $functions[$command.Name] = $command.ScriptBlock.ToString()
}

foreach ($subscriptionId in $SubscriptionIds) {
    $resourceId = ''
    try {
        # ---
        # 1. 前回の記録を読み、このサブスクリプションの記録か確かめる。
        # ---
        $path = Join-Path $recordDirectory "$subscriptionId.json"
        $record = $null
        if (Test-Path $path) {
            $record = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
            if ($record.Context.SubscriptionId -ne $subscriptionId -or $record.Locks -isnot [array] -or $record.OldSettings -isnot [array]) {
                throw "記録とサブスクリプションが一致しません: $path"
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
        $subscription = Invoke-ArmRequest "/subscriptions/$subscriptionId" -ApiVersion '2022-12-01'
        $subscriptionState = $subscription.state
        if ($subscriptionState -ne 'Enabled') {
            throw "サブスクリプションが有効ではありません（キャンセル済みなど）: $subscriptionState"
        }
        if ($Action -ne 'Check') {
            $payload = $script:accessToken.accessToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
            $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload + '=' * ((4 - $payload.Length % 4) % 4))) | ConvertFrom-Json
            if ($claims.idtyp -eq 'user' -and 'mfa' -notin @($claims.amr) -and 'p1' -notin @($claims.acrs)) {
                throw 'Azureへの書き込みに必要なMFAがトークンにありません。Azure portalにMFAでサインインし直してから、Cloud Shellを開き直してください。'
            }
        }

        # ---
        # 3. 環境を決め、移行元のLog Analyticsと旧DCRを選ぶ。
        # 戻す（Restore）は記録の環境を使う。ほかは、サブスクリプション名に入った環境名から決める。
        # 環境名が見つからない、または2つ以上入っている場合は、決められないため止める。
        # ---
        if ($Action -eq 'Restore') {
            if (-not $record) {
                # 前回のRestoreで戻し終えたサブスクリプションは、もう一度指定されてもNGにしない。
                if (@(Get-ChildItem (Join-Path $recordDirectory 'restored') -Filter "$subscriptionId-*.json" -ErrorAction SilentlyContinue).Count) {
                    $results += [pscustomobject]@{ SubscriptionId = $subscriptionId; Id = ''; Kind = 'Lock'; Result = 'OK'; Detail = '戻し済み。記録はrecords/restored/にある' }
                    continue
                }
                throw "記録がありません。ダウンロードしたowner_cleanup_records.zipを、このファイルと同じ場所へアップロードしてから実行してください: $path"
            }
            $environment = $record.Context.Environment
        }
        else {
            $patterns = @{ prod = 'prod'; stg = 'stg'; dev = 'dev|sand' }
            $matched = @(foreach ($name in @('prod', 'stg', 'dev')) {
                if ($subscription.displayName -match $patterns[$name]) {
                    $name
                }
            })
            if ($matched.Count -ne 1) {
                throw "サブスクリプション名から環境（prod・stg・dev）を判断できません: $($subscription.displayName)"
            }
            $environment = $matched[0]
        }
        $settings = $environmentSettings[$environment]
        if (-not $settings) {
            throw "記録の環境が不正です: $environment"
        }
        $targetWorkspaceId = $settings.WorkspaceId
        $oldDcrIds = @(foreach ($name in $settings.DcrNames) {
            "/subscriptions/$($settings.HubSubscriptionId)/resourceGroups/$($settings.ResourceGroup)/providers/Microsoft.Insights/dataCollectionRules/$name"
        })
        $context = @{ Environment = $environment; SourceWorkspace = $targetWorkspaceId; OldDcrIds = $oldDcrIds; SubscriptionId = $subscriptionId }
        if ($record -and -not (Test-Configuration $record.Context $context -Exact)) {
            throw "記録と環境・移行元が一致しません: $path"
        }

        if ($Action -ne 'Restore') {
            # ---
            # 4. 旧設定を探す。リソースの一覧から、診断設定を調べるリソースと、関連付けを調べるマシンを集める。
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
                    foreach ($function in ($using:functions).GetEnumerator()) {
                        Set-Item "function:$($function.Key)" ([scriptblock]::Create($function.Value))
                    }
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
            # 5. 確認：旧設定が残っている、またはロックを外したまま（記録が残っている）ならNGにする。Azureへは読み取りだけ。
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
            # 6. 基盤側の事前準備（ポリシーの適用除外）が済んでいるか確かめる。
            # 済んでいないと、旧設定を削除しても、ポリシーが作り直すため、ロックを外す前に止める。
            # 適用除外はサブスクリプションに作るため、読むにはサブスクリプションの閲覧権限が要る。
            # ---
            foreach ($assignment in $settings.Assignments) {
                $exemptionId = "/subscriptions/$subscriptionId/providers/Microsoft.Authorization/policyExemptions/log-migration-$environment-$assignment"
                try {
                    $exemption = Invoke-ArmRequest $exemptionId -ApiVersion '2022-07-01-preview' -Optional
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

            # ---
            # 7. 旧設定か、その親（リソース・リソースグループ・サブスクリプション）に付いた削除ロック・読み取り専用ロックを選ぶ。
            # 種類を確認できないロックがあれば、このサブスクリプションのロックは1件も外さず、旧設定も削除しない。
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
                        throw "ロックの種類を確認できないため、ロックを外さず、旧設定も削除しません: $($lock.properties.level) $($lock.id)"
                    }
                    $locks += $lock
                }
                $url = $page.nextLink
            }
        }

        if ($Action -eq 'Remove') {
            # ---
            # 8. 外す前に、ロックの定義（種類・メモ・所有者）を記録へ書く。一時ファイルへ書き終えてから置き換える。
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
                $null = New-Item $recordDirectory -ItemType Directory -Force
                [IO.File]::WriteAllText("$path.tmp", (ConvertTo-Json $record -Depth 20), [Text.Encoding]::UTF8)
                if (Test-Path $path) { [IO.File]::Replace("$path.tmp", $path, [NullString]::Value) } else { [IO.File]::Move("$path.tmp", $path) }
            }

            # ---
            # 9. ロックを外し、読み直して無くなったことを確かめる。外した直後は外す前の内容が返ることがあるため、10秒ずつ6回まで読み直す。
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
            # 10. 削除する前に、旧設定に効くロックがないことを確かめ、削除する直前の旧設定の値を記録へ書く。
            # ロックがあれば、1件も削除せずに止める。先にRemoveでロックを外す。
            # ---
            if ($locks.Count) {
                throw "旧設定にロックがあります: $(@($locks | ForEach-Object { "$($_.properties.level) $($_.id)" }) -join ' / ') 先にRemoveでロックを外してください。"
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
                $null = New-Item $recordDirectory -ItemType Directory -Force
                [IO.File]::WriteAllText("$path.tmp", (ConvertTo-Json $record -Depth 40), [Text.Encoding]::UTF8)
                if (Test-Path $path) { [IO.File]::Replace("$path.tmp", $path, [NullString]::Value) } else { [IO.File]::Move("$path.tmp", $path) }
            }

            # ---
            # 11. 旧DCRの関連付け、旧診断設定の順に削除し、読み直して無くなったことを確かめる。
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
        # 12. 戻す：記録したロックを、記録した定義で作り、読み直して一致を確かめる。作った直後は10秒ずつ6回まで読み直す。
        # 同じ定義のロックがすでにあれば作り直さない。別の値に変わっていれば、上書きせずNGにする。
        # 作れず、ロックの場所（リソース・リソースグループ）が作業中に削除されていた場合は、戻す先がないため飛ばす。
        # ---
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
                    $removed = -not (Invoke-ArmRequest $scope -ApiVersion '2022-09-01' -Optional)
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
            $doneDirectory = Join-Path $recordDirectory 'restored'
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
# 13. 残っている記録を1つのzipにまとめ直す。Removeの後に、戻すロックのある記録があれば、ダウンロードを案内する。
# 記録がすべてrestored/へ移っていれば、zipは残らない。
# ---
$lockRecords = @()
if ($Action -ne 'Check') {
    Remove-Item (Join-Path $PSScriptRoot 'owner_cleanup_records*.zip') -ErrorAction SilentlyContinue
    $recordFiles = @(Get-ChildItem $recordDirectory -Filter '*.json' -File -ErrorAction SilentlyContinue)
    if ($recordFiles.Count) {
        Compress-Archive -Path $recordFiles.FullName -DestinationPath $recordArchive -Force
        $lockRecords = @($recordFiles | Where-Object { (Get-Content $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable).Locks.Count })
    }
}

# ---
# 14. 結果をCSVへ書き出す。NGが一つでもあれば止める。
# ---
$null = New-Item $OutputDirectory -ItemType Directory -Force
$resultPath = Join-Path $OutputDirectory "$($Action.ToLowerInvariant()).csv"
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
if ($Action -eq 'Remove' -and $lockRecords.Count) {
    Write-Host "ロックの記録: $recordArchive"
    Write-Host 'ロックを外しています。Cloud Shellが切断されると記録が消えるため、［ファイルの管理］→［ダウンロード］で、このファイルをダウンロードしてください。'
}
if ($results.Result -contains 'NG') {
    throw "NGがあります。$resultPath を確認してください。"
}
