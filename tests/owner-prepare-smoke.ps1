#Requires -Version 7.0
param([string]$Repository = (Split-Path $PSScriptRoot -Parent))
$ErrorActionPreference = 'Stop'

# ---
# 準備：正本の試験（migration-smoke.ps1）から、Azureの応答を置き換える関数と応答の用意（Reset-Fixtureなど）を読み込む。
# 正本の試験は変えず、テストケースの前までの部分だけを使う。
# ---
$canonicalTest = Join-Path $Repository 'tests/migration-smoke.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($canonicalTest, [ref]$null, [ref]$null)
$mainTry = @($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] })[0]
$setupText = $ast.Extent.Text.Substring($ast.ParamBlock.Extent.EndOffset, $mainTry.Extent.StartOffset - $ast.ParamBlock.Extent.EndOffset)
# 正本の試験の関数は、$Repositoryをmigrationフォルダとして使う。
$tool = Join-Path $Repository 'tools/owner_prepare/prepare_owner_cleanup.ps1'
$Repository = Join-Path $Repository 'migration'
. ([scriptblock]::Create($setupText))
$checks = 0
$scenarioCount = 0

function Assert-PrepareTest {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "$script:scenario / $Message"
    }
}
# 書き込みの本文を、項目の順番によらず比べられるJSONにする。
function ConvertTo-SortedJson {
    param($Value)
    $sort = {
        param($Item)
        if ($Item -is [Collections.IDictionary]) {
            $sorted = [ordered]@{}
            foreach ($key in @($Item.Keys | Sort-Object)) { $sorted[$key] = & $sort $Item[$key] }
            return $sorted
        }
        if ($Item -is [pscustomobject]) {
            $sorted = [ordered]@{}
            foreach ($name in @($Item.PSObject.Properties.Name | Sort-Object)) { $sorted[$name] = & $sort $Item.$name }
            return $sorted
        }
        if ($Item -is [array]) {
            return , @($Item | ForEach-Object { & $sort $_ })
        }
        return $Item
    }
    ConvertTo-Json (& $sort $Value) -Depth 50 -Compress
}
# 正本の応答の用意で、事前準備ツールを実行できるフォルダを作る。
# 応答は、書き込みの前に事前準備の記録（records/dev/prepare/<Sub ID>.json）があることを確かめる。
function Reset-PrepareFixture {
    param([switch]$NoSources, [string]$Vm = 'Log')
    $definition = (Get-Item function:Invoke-RestMethod).Definition
    $prepared = $definition.Replace('"records/dev/$subscription.json"', '"records/dev/prepare/$subscription.json"').Replace('"records/dev/$addedId.json"', '"records/dev/prepare/$addedId.json"')
    if ($prepared -eq $definition) {
        throw '正本の試験の、記録を確かめる処理を置き換えられません。'
    }
    Set-Item function:Invoke-RestMethod ([scriptblock]::Create($prepared))
    try { Reset-Fixture -Diagnostic 'Storage' -Vm $Vm -NoSources:$NoSources }
    finally { Set-Item function:Invoke-RestMethod ([scriptblock]::Create($definition)) }
    $root = $global:ProceduralFixture.Repository
    $null = New-Item (Join-Path $root 'migration'), (Join-Path $root 'tools/owner_prepare') -ItemType Directory
    Copy-Item (Join-Path $root 'common.ps1') (Join-Path $root 'migration/common.ps1')
    Copy-Item $tool (Join-Path $root 'tools/owner_prepare')
    $global:ProceduralFixture.Repository = Join-Path $root 'migration'
    Write-FixtureCsv
}
function Invoke-Prepare {
    param([string]$Action = 'Prepare', [string[]]$SubscriptionIds)
    $script:failed = $false
    $script:errorMessage = ''
    $selection = @{}
    if ($PSBoundParameters.ContainsKey('SubscriptionIds')) {
        $selection.SubscriptionIds = $SubscriptionIds
    }
    $output = Join-Path $global:ProceduralFixture.Repository 'generated'
    $csv = Join-Path $output "prepare_owner_$($Action.ToLowerInvariant())_dev.csv"
    Remove-Item $csv -ErrorAction SilentlyContinue
    try { $null = & (Join-Path $global:ProceduralFixture.Repository '../tools/owner_prepare/prepare_owner_cleanup.ps1') -Action $Action -OutputDirectory $output @selection 6> $null }
    catch { $script:failed = $true; $script:errorMessage = $_.Exception.Message }
    $script:rows = @(if (Test-Path $csv) { Import-Csv $csv })
}
function Get-WriteBodies {
    $bodies = @{}
    foreach ($write in $global:ProceduralFixture.Writes) {
        if ($write.Method -in @('PUT', 'PATCH')) {
            $bodies[$write.Id] = ConvertTo-SortedJson $write.Body
        }
    }
    $bodies
}

try {
    # ---
    # 正本と同じ設定値：正本のstep1が作る適用除外・除外一覧・保存先・DCRと、同じIDへ同じ値を書く。診断設定と関連付けは作らない。
    # ---
    $scenario = '正本と同じ設定値'
    $scenarioCount++
    Reset-Fixture -Diagnostic 'Storage' -Vm 'Log'
    Invoke-ReplayStep copy
    $canonical = Get-WriteBodies
    $expected = @{}
    foreach ($id in $canonical.Keys) {
        if ($id -notmatch '/providers/Microsoft\.Insights/(diagnosticSettings|dataCollectionRuleAssociations)/') {
            $expected[$id] = $canonical[$id]
        }
    }
    Reset-PrepareFixture
    Invoke-Prepare
    $prepared = Get-WriteBodies
    Assert-PrepareTest (-not $failed) "事前準備が失敗しました: $errorMessage $(($rows | Where-Object Result -eq NG | ForEach-Object { $_.Kind + ' ' + $_.ResourceId + ' ' + $_.Detail }) -join ' / ')"
    Assert-PrepareTest (@($expected.Keys | Sort-Object) -join ',' -eq (@($prepared.Keys | Sort-Object) -join ',')) "書き込む先が正本と違います: $(@($prepared.Keys | Sort-Object) -join ', ')"
    foreach ($id in $expected.Keys) {
        Assert-PrepareTest ($prepared[$id] -eq $expected[$id]) "設定値が正本と違います: $id"
    }
    Assert-PrepareTest (@($expected.Keys | Where-Object { $_ -match '/dataCollectionRules/' }).Count -eq 2 -and @($expected.Keys | Where-Object { $_ -match '/policyExemptions/' }).Count -eq 6) 'VMのある2つのサブスクリプションで、DCRと適用除外を比べていません。'
    Assert-PrepareTest (-not $global:ProceduralFixture.WriteBeforeBackup) '記録を書く前にAzureへ書き込んでいます。'
    $variable = Get-FixtureExcludedIds
    Assert-PrepareTest (@($global:ProceduralFixture.Subscriptions | Where-Object { $_ -in $variable.Ids }).Count -eq 2) '除外一覧へSub IDを追加していません。'
    Assert-PrepareTest (@(Get-ChildItem (Join-Path $global:ProceduralFixture.Repository 'records/dev') -Filter '*.json').Count -eq 0) '正本の作業記録の場所に記録を置いています。'

    # ---
    # もう一度実行：同じ設定なら書き込まない。
    # ---
    $scenario = '再実行'
    $scenarioCount++
    Reset-Observation
    Invoke-Prepare
    Assert-PrepareTest (-not $failed -and $global:ProceduralFixture.Writes.Count -eq 0) '同じ設定なのに書き込んでいます。'

    # ---
    # 確認：旧設定が残っている間はNG。利用者が旧設定を削除すると、OKになる。Azureへは読み取りだけ。
    # ---
    $scenario = '確認'
    $scenarioCount++
    Reset-Observation
    Invoke-Prepare -Action Check
    Assert-PrepareTest ($failed -and @($rows | Where-Object Result -eq 'NG').Count -eq 4 -and $global:ProceduralFixture.Writes.Count -eq 0) '残っている旧設定をNGにしていないか、書き込んでいます。'
    foreach ($id in @($global:ProceduralFixture.Resources.Keys)) {
        $resource = $global:ProceduralFixture.Resources[$id]
        if (($id -like '*/diagnosticSettings/*' -and $resource.properties.workspaceId -eq $global:ProceduralFixture.SourceWorkspace) -or
            ($id -like '*/dataCollectionRuleAssociations/*' -and $resource.properties.dataCollectionRuleId -in $global:ProceduralFixture.OldDcrIds)) {
            $global:ProceduralFixture.Resources.Remove($id)
        }
    }
    Invoke-Prepare -Action Check
    Assert-PrepareTest (-not $failed -and @($rows | Where-Object Result -eq 'OK').Count -eq 2) '旧設定を削除した後もNGにしています。'

    # ---
    # ロック：旧設定に効くロックでは止めない。作成先に効くロックがあるサブスクリプションは、書き込まずに止める。
    # ---
    $scenario = 'ロック'
    $scenarioCount++
    Reset-PrepareFixture
    $subscriptions = $global:ProceduralFixture.Subscriptions
    $global:ProceduralFixture.Locks = @(
        @{ id = "/subscriptions/$($subscriptions[0])/resourceGroups/rg-source/providers/Microsoft.Authorization/locks/old"; properties = @{ level = 'ReadOnly' } }
        @{ id = "/subscriptions/$($subscriptions[0])/providers/Microsoft.Authorization/locks/subscription"; properties = @{ level = 'CanNotDelete' } }
    )
    Invoke-Prepare
    Assert-PrepareTest ($failed -and @($rows | Where-Object { $_.SubscriptionId -eq $subscriptions[0] -and $_.Result -eq 'NG' }).Detail -match 'ロック') 'サブスクリプション全体のロックで止めていません。'
    Assert-PrepareTest (@(Get-FixtureSubscriptionWrites $subscriptions[0]).Count -eq 0 -and @(Get-FixtureSubscriptionWrites $subscriptions[1]).Count -gt 0) '止めたサブスクリプションへ書き込んだか、ほかのサブスクリプションを続けていません。'
    Reset-Observation
    $global:ProceduralFixture.Locks = @($global:ProceduralFixture.Locks[0])
    Invoke-Prepare -SubscriptionIds $subscriptions[0]
    Assert-PrepareTest (-not $failed -and @(Get-FixtureSubscriptionWrites $subscriptions[0]).Count -gt 0) "旧設定のロックで止めています: $errorMessage"
    Assert-PrepareTest (@($global:ProceduralFixture.Writes | Where-Object { $_.Id -match '/providers/Microsoft\.Insights/(diagnosticSettings|dataCollectionRuleAssociations)/' }).Count -eq 0) '診断設定か関連付けへ書き込んでいます。'

    # ---
    # VMがない：旧DCRの関連付けがなければ、新DCRを作らない。VmLogDestinationがNoneの場合も作らない。
    # ---
    $scenario = 'VMがない'
    $scenarioCount++
    Reset-PrepareFixture -NoSources
    Invoke-Prepare
    Assert-PrepareTest (-not $failed -and @($global:ProceduralFixture.Writes | Where-Object Id -match '/dataCollectionRules/').Count -eq 0 -and @($global:ProceduralFixture.Writes | Where-Object Id -match '/storageAccounts/[^/]+$').Count -eq 2) 'VMがないのに新DCRを作ったか、保存先を作っていません。'
    Reset-PrepareFixture -Vm 'None'
    Invoke-Prepare
    Assert-PrepareTest (-not $failed -and @($global:ProceduralFixture.Writes | Where-Object Id -match '/dataCollectionRules/').Count -eq 0) 'VMログを送らない設定なのに新DCRを作っています。'

    # ---
    # MFAとSub IDの指定：MFAがなければ書き込まない。targets.csvにないIDや重複は、Azureへ問い合わせる前に止める。
    # ---
    $scenario = 'MFAとSub IDの指定'
    $scenarioCount++
    Reset-PrepareFixture
    $global:ProceduralFixture.TokenClaims = @{ idtyp = 'user'; amr = @('pwd') }
    Invoke-Prepare
    Assert-PrepareTest ($failed -and @($rows | Where-Object { $_.Detail -match 'MFA' }).Count -eq 2 -and $global:ProceduralFixture.Writes.Count -eq 0) 'MFAがないのに書き込んでいます。'
    $global:ProceduralFixture.TokenClaims = @{ idtyp = 'user'; amr = @('pwd', 'mfa') }
    foreach ($selection in @(, @('44444444-4444-4444-4444-444444444444')), @(, @($subscriptions[0], $subscriptions[0]))) {
        Reset-Observation
        Invoke-Prepare -SubscriptionIds $selection[0]
        Assert-PrepareTest ($failed -and $errorMessage -match '重複なく' -and $global:ProceduralFixture.Requests.Count -eq 0) "誤ったSub IDの指定で止めていません: $($selection[0] -join ',')"
    }
    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    if (Test-Path $scratch) {
        Remove-Item $scratch -Recurse -Force
    }
    $global:ProceduralFixture = $null
    [ProceduralReplay.SharedFixture]::State = $null
}
