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
    # 先頭がtargetのCSVは、環境に関係なくすべて変換する。本番のWebアプリなしに2件、Webアプリありは見出しだけ、手で分けた開発の-lockと、targetで始まる別名のCSVに1件ずつ。
    # 同じフォルダにある、ほかのツールの結果CSVは読まないことも確かめる。
    $prodRows = @(
        [pscustomobject][ordered]@{ SubscriptionName = $ids[0]; ResourceGroup = 'rg-pay-prod-monitor-01'; StorageAccount = 'stpayprodarchjpe01'; WorkspaceName = 'log-pay-prod-archive-01'; LogDestination = 'Storage'; VmLogDestination = 'Log' }
        [pscustomobject][ordered]@{ SubscriptionName = $ids[1]; ResourceGroup = 'rg-<サービス略称>-prod-monitor-01'; StorageAccount = 'st<サービス略称>prodarchjpe01'; WorkspaceName = 'log-<サービス略称>-prod-archive-01'; LogDestination = 'Storage'; VmLogDestination = 'Log' }
    )
    $prodRows | Export-Csv (Join-Path $scratch 'targets-prod.csv') -Encoding utf8BOM
    $columns -join ',' | Set-Content (Join-Path $scratch 'targets-prod-appservice.csv') -Encoding utf8BOM
    $lockRows = @([pscustomobject][ordered]@{ SubscriptionName = $ids[2]; ResourceGroup = 'rg-cat-prod-monitor-01'; StorageAccount = 'stcatprodarchjpe01'; WorkspaceName = 'log-cat-prod-archive-01'; LogDestination = 'Log'; VmLogDestination = 'Log' })
    $lockRows | Export-Csv (Join-Path $scratch 'targets-dev-lock.csv') -Encoding utf8BOM
    $prodRows[1] | Export-Csv (Join-Path $scratch 'target_manual.csv') -Encoding utf8BOM
    'not-target' | Set-Content (Join-Path $scratch 'locks_dev.csv')
    [pscustomobject]@{ SubscriptionName = 'orders-prod'; WebApps = 1 } | Export-Csv (Join-Path $scratch 'estimate-appservice-dev.csv') -Encoding utf8BOM
    $inputNames = @('targets-prod.csv', 'targets-prod-appservice.csv', 'targets-dev-lock.csv', 'target_manual.csv', 'locks_dev.csv', 'estimate-appservice-dev.csv')
    $inputHashes = $inputNames | ForEach-Object { (Get-FileHash (Join-Path $scratch $_)).Hash }

    & $Converter -Directory $scratch *> (Join-Path $scratch 'normal.log')
    $outputPath = Join-Path $scratch 'targets-prod-names.csv'
    $appServicePath = Join-Path $scratch 'targets-prod-appservice-names.csv'
    $lockPath = Join-Path $scratch 'targets-dev-lock-names.csv'
    $manualPath = Join-Path $scratch 'target_manual-names.csv'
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
    $lockOutput = @(Import-Csv $lockPath)
    Assert-NameTest ($lockOutput.Count -eq 1 -and $lockOutput[0].SubscriptionName -ceq 'catalog-prod' -and $lockOutput[0].WorkspaceName -ceq 'log-cat-prod-archive-01') '別の環境の手で分けたCSV（-lock）を名前に置き換えていません。'
    $manualOutput = @(Import-Csv $manualPath)
    Assert-NameTest ($manualOutput.Count -eq 1 -and $manualOutput[0].SubscriptionName -ceq 'orders-prod') 'targetで始まる別名のCSVを名前に置き換えていません。'
    foreach ($path in @($outputPath, $appServicePath, $lockPath, $manualPath)) {
        Assert-NameTest ((([IO.File]::ReadAllBytes($path))[0..2] -join ',') -eq '239,187,191') 'CSVがUTF-8 BOM付きではありません。'
    }
    $afterHashes = $inputNames | ForEach-Object { (Get-FileHash (Join-Path $scratch $_)).Hash }
    Assert-NameTest (($afterHashes -join ',') -ceq ($inputHashes -join ',')) '元のCSVか、ほかのツールのCSVを書き換えています。'
    Assert-NameTest (@(Get-ChildItem $scratch -Filter *-names.csv).Count -eq 4) 'targetで始まらないCSVを書き出しています。'
    Assert-NameTest ((Get-Content (Join-Path $scratch 'normal.log') -Raw) -notmatch '複数あります') '重複のない名前を警告しています。'

    # 一覧にないIDがあれば止め、前回の出力を上書きしない。
    $scenario = '一覧にないID'
    $prodRows[1].SubscriptionName = $ids[3]
    $prodRows | Export-Csv (Join-Path $scratch 'targets-prod.csv') -Encoding utf8BOM
    $before = Get-FolderHash $scratch
    $failed = $false
    try { & $Converter -Directory $scratch *> (Join-Path $scratch 'missing.log') }
    catch { $failed = $_.Exception.Message -match [regex]::Escape($ids[3]) }
    Assert-NameTest $failed '一覧にないIDを止めていないか、IDをメッセージに出していません。'
    Assert-NameTest ((Get-FolderHash $scratch) -ceq $before) '止めたのにCSVを書き出しています。'

    # 同じ名前が複数あれば警告し、名前のCSVは書き出す。
    $scenario = '名前の重複'
    $prodRows[1].SubscriptionName = $ids[1]
    $prodRows | Export-Csv (Join-Path $scratch 'targets-prod.csv') -Encoding utf8BOM
    Remove-Item $outputPath, $appServicePath, $lockPath, $manualPath
    $global:NameConverterFixture.Accounts += @{ id = $ids[3]; name = 'ORDERS-PROD'; tenantId = 't2' }
    & $Converter -Directory $scratch *> (Join-Path $scratch 'duplicate.log')
    $log = Get-Content (Join-Path $scratch 'duplicate.log') -Raw
    Assert-NameTest ([regex]::Matches($log, '複数あります').Count -eq 2 -and $log -match [regex]::Escape($ids[1]) -and $log -notmatch [regex]::Escape($ids[0])) '重複した名前だけを、出てくるCSVごとに警告していません。'
    Assert-NameTest ((@(Import-Csv $outputPath).SubscriptionName -join ',') -ceq '決済-本番 "共有" 😀,orders-prod') '重複があるときの出力が違います。'
    # 前回書き出した-names.csvは、変換の対象にしない。もう一度実行しても止まらない。
    & $Converter -Directory $scratch *> (Join-Path $scratch 'rerun.log')
    Assert-NameTest (@(Get-ChildItem $scratch -Filter *-names-names.csv).Count -eq 0) '書き出した-names.csvをもう一度変換しています。'

    # SubscriptionName列がないCSVが1つでもあれば、一覧を読まず何も書き出さない。
    $scenario = 'SubscriptionName列なし'
    'ResourceGroup,StorageAccount' | Set-Content (Join-Path $scratch 'targets-prod-memo.csv')
    $before = Get-FolderHash $scratch
    $callStart = $global:NameConverterFixture.Calls
    $failed = $false
    try { & $Converter -Directory $scratch *> (Join-Path $scratch 'nocolumn.log') }
    catch { $failed = $_.Exception.Message -match 'targets-prod-memo\.csv' }
    Assert-NameTest $failed 'SubscriptionName列がないCSVで止めていないか、ファイル名を出していません。'
    Assert-NameTest ($global:NameConverterFixture.Calls -eq $callStart) '列がないのに一覧を読んでいます。'
    Assert-NameTest ((Get-FolderHash $scratch) -ceq $before) '列がないのにCSVを書き出しています。'
    Remove-Item (Join-Path $scratch 'targets-prod-memo.csv')

    # targetで始まるCSVがなければ、一覧を読まず何も書き出さない。ほかのツールのCSVと、作ったCSVだけのフォルダで確かめる。
    $scenario = 'CSVなし'
    $emptyFolder = Join-Path $scratch 'empty'
    $null = New-Item $emptyFolder -ItemType Directory
    Copy-Item (Join-Path $scratch 'locks_dev.csv'), $outputPath $emptyFolder
    $before = Get-FolderHash $emptyFolder
    $callStart = $global:NameConverterFixture.Calls
    $failed = $false
    try { & $Converter -Directory $emptyFolder *> (Join-Path $scratch 'nofile.log') }
    catch { $failed = $true }
    Assert-NameTest $failed 'CSVがないのに止めていません。'
    Assert-NameTest ($global:NameConverterFixture.Calls -eq $callStart) 'CSVがないのに一覧を読んでいます。'
    Assert-NameTest ((Get-FolderHash $emptyFolder) -ceq $before) 'CSVがないのに書き出しています。'
    $before = Get-FolderHash $scratch

    # 一覧の取得に失敗したら止め、前回の出力を上書きしない。
    $scenario = '一覧取得失敗'
    $global:NameConverterFixture.Fail = $true
    $failed = $false
    try { & $Converter -Directory $scratch *> (Join-Path $scratch 'failure.log') }
    catch { $failed = $true }
    $global:NameConverterFixture.Fail = $false
    Assert-NameTest $failed '一覧の取得失敗を成功として扱っています。'
    Assert-NameTest ((Get-FolderHash $scratch) -ceq $before) '取得失敗時にCSVを書き出しています。'

    Assert-NameTest ($global:NameConverterFixture.AsciiCalls -eq $global:NameConverterFixture.Calls) 'JSONをASCII文字で受け取るquery・tsv指定がないCLI要求があります。'
    "PASS: $scenarioCount シナリオ、$checks 判定。Azureへの通信は0件。"
}
finally {
    Remove-Item $scratch -Recurse -Force
    Remove-Variable NameConverterFixture -Scope Global
}
