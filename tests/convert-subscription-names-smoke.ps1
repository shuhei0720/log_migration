#Requires -Version 7.0
param([string]$Converter = (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools/targets/convert_subscription_names.ps1'))
$ErrorActionPreference = 'Stop'
$checks = 0
$scenarioCount = 6
$scenario = '正常'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('convert-names-' + [guid]::NewGuid().ToString('N'))
$null = New-Item $scratch -ItemType Directory
$columns = @('SubscriptionName', 'ResourceGroup', 'StorageAccount', 'WorkspaceName', 'LogDestination', 'VmLogDestination')
$ids = @(1..4 | ForEach-Object { '00000000-0000-0000-0000-{0:d12}' -f $_ })
$global:NameConverterFixture = @{
    Calls = 0
    AsciiCalls = 0
    Fail = $false
    Accounts = @(
        @{ id = $ids[0]; name = '決済-本番 "共有" 😀'; tenantId = 't1' }
        @{ id = $ids[1]; name = 'orders-prod'; tenantId = 't1' }
        @{ id = $ids[2]; name = 'catalog-prod'; tenantId = 't1' }
    )
}

function Assert-NameTest {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "$script:scenario / $Message"
    }
}

# 指定フォルダにあるCSVのハッシュを、ファイル名順にまとめて返す。
function Get-FolderHash {
    param([string]$Directory)
    (Get-ChildItem $Directory -Filter *.csv | Sort-Object Name | ForEach-Object { $_.Name + '=' + (Get-FileHash $_.FullName).Hash }) -join ','
}

# Azure CLIを試験用の応答に置き換える。az account list以外は受け付けない。
function az {
    $arguments = @($args)
    if (($arguments[0..2] -join ' ') -ne 'account list --all') {
        throw 'この試験ではaz account list --all以外を禁止しています。'
    }
    $global:NameConverterFixture.Calls++
    $queryIndex = [Array]::IndexOf($arguments, '--query')
    $outputIndex = [Array]::IndexOf($arguments, '--output')
    if ($queryIndex -ge 0 -and $arguments[$queryIndex + 1] -ceq 'to_string( @ )' -and $outputIndex -ge 0 -and $arguments[$outputIndex + 1] -eq 'tsv') {
        $global:NameConverterFixture.AsciiCalls++
    }
    $global:LASTEXITCODE = 0
    if ($global:NameConverterFixture.Fail) {
        $global:LASTEXITCODE = 1
        return
    }
    ConvertTo-Json @($global:NameConverterFixture.Accounts) -EscapeHandling EscapeNonAscii -Depth 4 -Compress
}

try {
    # 本番のWebアプリなしに2件、Webアプリありは見出しだけ。開発のCSVは読まないことも確かめる。
    $prodRows = @(
        [pscustomobject][ordered]@{ SubscriptionName = $ids[0]; ResourceGroup = 'rg-pay-prod-monitor-01'; StorageAccount = 'stpayprodarchjpe01'; WorkspaceName = 'log-pay-prod-archive-01'; LogDestination = 'Storage'; VmLogDestination = 'Log' }
        [pscustomobject][ordered]@{ SubscriptionName = $ids[1]; ResourceGroup = 'rg-<サービス略称>-prod-monitor-01'; StorageAccount = 'st<サービス略称>prodarchjpe01'; WorkspaceName = 'log-<サービス略称>-prod-archive-01'; LogDestination = 'Storage'; VmLogDestination = 'Log' }
    )
    $prodRows | Export-Csv (Join-Path $scratch 'targets-prod.csv') -Encoding utf8BOM
    $columns -join ',' | Set-Content (Join-Path $scratch 'targets-prod-appservice.csv') -Encoding utf8BOM
    'previous-dev' | Set-Content (Join-Path $scratch 'targets-dev.csv')
    $inputHashes = @('targets-prod.csv', 'targets-prod-appservice.csv', 'targets-dev.csv') | ForEach-Object { (Get-FileHash (Join-Path $scratch $_)).Hash }

    & $Converter -Environment PROD -Directory $scratch *> (Join-Path $scratch 'normal.log')
    $outputPath = Join-Path $scratch 'targets-prod-names.csv'
    $appServicePath = Join-Path $scratch 'targets-prod-appservice-names.csv'
    $output = @(Import-Csv $outputPath)
    Assert-NameTest ($output.Count -eq 2) '行数が元のCSVと違います。'
    Assert-NameTest (($output[0].PSObject.Properties.Name -join ',') -ceq ($columns -join ',')) '列が元のCSVと違います。'
    Assert-NameTest ($output[0].SubscriptionName -ceq '決済-本番 "共有" 😀' -and $output[1].SubscriptionName -ceq 'orders-prod') 'IDを名前に置き換えていません。日本語・記号・絵文字も確認します。'
    foreach ($index in 0..1) {
        foreach ($column in $columns | Select-Object -Skip 1) {
            Assert-NameTest ($output[$index].$column -ceq $prodRows[$index].$column) "$column 列の値を変えています。"
        }
    }
    # 移行スクリプトと同じ条件で、名前から元のIDを一意に引けること。
    foreach ($index in 0..1) {
        $matched = @($global:NameConverterFixture.Accounts | Where-Object { $_.id -eq $output[$index].SubscriptionName -or $_.name -eq $output[$index].SubscriptionName })
        Assert-NameTest ($matched.Count -eq 1 -and $matched[0].id -eq $ids[$index]) '名前から元のサブスクリプションを引けません。'
    }
    Assert-NameTest (@(Import-Csv $appServicePath).Count -eq 0 -and (Get-Content $appServicePath -TotalCount 1) -ceq ($columns -join ',')) '0件のCSVが見出しだけになっていません。'
    foreach ($path in @($outputPath, $appServicePath)) {
        Assert-NameTest ((([IO.File]::ReadAllBytes($path))[0..2] -join ',') -eq '239,187,191') 'CSVがUTF-8 BOM付きではありません。'
    }
    $afterHashes = @('targets-prod.csv', 'targets-prod-appservice.csv', 'targets-dev.csv') | ForEach-Object { (Get-FileHash (Join-Path $scratch $_)).Hash }
    Assert-NameTest (($afterHashes -join ',') -ceq ($inputHashes -join ',')) '元のCSVかほかの環境のCSVを書き換えています。'
    Assert-NameTest (-not (Test-Path (Join-Path $scratch 'targets-dev-names.csv'))) 'ほかの環境のCSVを書き出しています。'
    Assert-NameTest ((Get-Content (Join-Path $scratch 'normal.log') -Raw) -notmatch '複数あります') '重複のない名前を警告しています。'

    # 一覧にないIDがあれば止め、前回の出力を上書きしない。
    $scenario = '一覧にないID'
    $prodRows[1].SubscriptionName = $ids[3]
    $prodRows | Export-Csv (Join-Path $scratch 'targets-prod.csv') -Encoding utf8BOM
    $before = Get-FolderHash $scratch
    $failed = $false
    try { & $Converter -Environment prod -Directory $scratch *> (Join-Path $scratch 'missing.log') }
    catch { $failed = $_.Exception.Message -match [regex]::Escape($ids[3]) }
    Assert-NameTest $failed '一覧にないIDを止めていないか、IDをメッセージに出していません。'
    Assert-NameTest ((Get-FolderHash $scratch) -ceq $before) '止めたのにCSVを書き出しています。'

    # 同じ名前が複数あれば警告し、名前のCSVは書き出す。
    $scenario = '名前の重複'
    $prodRows[1].SubscriptionName = $ids[1]
    $prodRows | Export-Csv (Join-Path $scratch 'targets-prod.csv') -Encoding utf8BOM
    Remove-Item $outputPath, $appServicePath
    $global:NameConverterFixture.Accounts += @{ id = $ids[3]; name = 'ORDERS-PROD'; tenantId = 't2' }
    & $Converter -Environment prod -Directory $scratch *> (Join-Path $scratch 'duplicate.log')
    $log = Get-Content (Join-Path $scratch 'duplicate.log') -Raw
    Assert-NameTest ([regex]::Matches($log, '複数あります').Count -eq 1 -and $log -match [regex]::Escape($ids[1])) '重複した名前だけを警告していません。'
    Assert-NameTest ((@(Import-Csv $outputPath).SubscriptionName -join ',') -ceq '決済-本番 "共有" 😀,orders-prod') '重複があるときの出力が違います。'

    # CSVがなければ、一覧を読まず何も書き出さない。
    $scenario = 'CSVなし'
    $before = Get-FolderHash $scratch
    $callStart = $global:NameConverterFixture.Calls
    $failed = $false
    try { & $Converter -Environment stg -Directory $scratch *> (Join-Path $scratch 'nofile.log') }
    catch { $failed = $true }
    Assert-NameTest $failed 'CSVがないのに止めていません。'
    Assert-NameTest ($global:NameConverterFixture.Calls -eq $callStart) 'CSVがないのに一覧を読んでいます。'
    Assert-NameTest ((Get-FolderHash $scratch) -ceq $before) 'CSVがないのに書き出しています。'

    # 一覧の取得に失敗したら止め、前回の出力を上書きしない。
    $scenario = '一覧取得失敗'
    $global:NameConverterFixture.Fail = $true
    $failed = $false
    try { & $Converter -Environment prod -Directory $scratch *> (Join-Path $scratch 'failure.log') }
    catch { $failed = $true }
    $global:NameConverterFixture.Fail = $false
    Assert-NameTest $failed '一覧の取得失敗を成功として扱っています。'
    Assert-NameTest ((Get-FolderHash $scratch) -ceq $before) '取得失敗時にCSVを書き出しています。'

    # 無効な環境名と空の指定は、一覧を読まずに拒否する。
    $scenario = '引数の拒否'
    foreach ($invalidEnvironment in @('all', $null)) {
        $callStart = $global:NameConverterFixture.Calls
        $failed = $false
        try { & $Converter -Environment $invalidEnvironment -Directory $scratch *> (Join-Path $scratch 'invalid.log') }
        catch { $failed = $true }
        Assert-NameTest $failed '無効または空の環境指定を受け入れています。'
        Assert-NameTest ($global:NameConverterFixture.Calls -eq $callStart) '引数のエラーでも一覧を読んでいます。'
    }
    Assert-NameTest ($global:NameConverterFixture.AsciiCalls -eq $global:NameConverterFixture.Calls) 'JSONをASCII文字で受け取るquery・tsv指定がないCLI要求があります。'
    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    Remove-Item $scratch -Recurse -Force
    Remove-Variable NameConverterFixture -Scope Global
}
