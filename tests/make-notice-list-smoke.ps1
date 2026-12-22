#Requires -Version 7.0
param([string]$Tool = (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools/targets/make_notice_list.ps1'))
$ErrorActionPreference = 'Stop'
$checks = 0
$scenarioCount = 7
$scenario = '正常'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('notice-list-' + [guid]::NewGuid().ToString('N'))
$null = New-Item $scratch -ItemType Directory
$columns = @('SubscriptionName', 'ResourceGroup', 'StorageAccount', 'WorkspaceName', 'LogDestination', 'VmLogDestination')
$outputPath = Join-Path $scratch 'notice-list.csv'

function Assert-NoticeTest {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) {
        throw "$script:scenario / $Message"
    }
}

# 架空のサブスクリプション名で、-names.csvを1つ作る。件数0なら見出しだけにする。
function New-NamesCsv {
    param([string]$FileName, [string]$Prefix, [int]$Count)
    $path = Join-Path $scratch $FileName
    $columns -join ',' | Set-Content $path -Encoding utf8BOM
    if ($Count) {
        @(1..$Count | ForEach-Object {
                [pscustomobject][ordered]@{ SubscriptionName = "$Prefix-$_"; ResourceGroup = "rg-$Prefix$_-monitor-01"; StorageAccount = "st$($Prefix.ToLower())$_"; WorkspaceName = "log-$Prefix$_-archive-01"; LogDestination = 'Storage'; VmLogDestination = 'Log' }
            }) | Export-Csv $path -Encoding utf8BOM
    }
}

# 止まる場合に、エラーの文言を確かめ、前回の一覧を書き換えていないことを確かめる。
function Assert-Stopped {
    param([string]$Pattern, [string]$Message, [string]$ToolPath = $Tool)
    $before = (Get-FileHash $outputPath).Hash
    $failed = $false
    try { & $ToolPath -Directory $scratch -OutputPath $outputPath *> (Join-Path $scratch 'stop.log') }
    catch { $failed = $_.Exception.Message -match $Pattern }
    Assert-NoticeTest $failed $Message
    Assert-NoticeTest ((Get-FileHash $outputPath).Hash -ceq $before) '止めたのに一覧を書き出しています。'
}

try {
    # 日程に割り当てた10個の-names.csvを作る。本番のApp Serviceなしは45件で、43件目と44件目で日が分かれる。
    # 移行用のCSV、ほかのツールのCSV、割り当てのない見出しだけの-names.csvは読まないことも確かめる。
    $counts = [ordered]@{
        'targets-dev-names.csv' = 2; 'targets-dev-appservice-names.csv' = 1; 'targets-stg-names.csv' = 1; 'targets-stg-appservice-names.csv' = 0
        'targets-prod-names.csv' = 45; 'targets-prod-appservice-names.csv' = 1; 'targets-dev-lock-names.csv' = 1; 'targets-stg-lock-names.csv' = 1
        'targets-prod-lock-names.csv' = 1; 'targets-prod-appservice-lock-names.csv' = 1
    }
    foreach ($fileName in $counts.Keys) {
        New-NamesCsv $fileName ($fileName -replace '^targets-|-names\.csv$', '') $counts[$fileName]
    }
    New-NamesCsv 'targets-prod.csv' 'id' 3
    New-NamesCsv 'targets-dev-memo-names.csv' 'memo' 0
    'not-target' | Set-Content (Join-Path $scratch 'locks_dev.csv')
    $inputHashes = (Get-ChildItem $scratch -Filter *.csv | Sort-Object Name | ForEach-Object { (Get-FileHash $_.FullName).Hash }) -join ','

    & $Tool -Directory $scratch -OutputPath $outputPath *> (Join-Path $scratch 'normal.log')
    $list = @(Import-Csv $outputPath)
    Assert-NoticeTest ($list.Count -eq 54) '一覧の件数が、割り当てたCSVの合計と違います。'
    Assert-NoticeTest (($list[0].PSObject.Properties.Name -join ',') -ceq '日程,サブスクリプション名,リソースグループ,ストレージ,ログアナ') '一覧の列が違います。'
    Assert-NoticeTest ($list[0].'日程' -ceq '1/19(火) 14:00〜' -and $list[0].'サブスクリプション名' -ceq 'dev-1' -and $list[0].'リソースグループ' -ceq 'rg-dev1-monitor-01' -and $list[0].'ストレージ' -ceq 'stdev1' -and $list[0].'ログアナ' -ceq 'log-dev1-archive-01') '先頭の行の値が、元のCSVと違います。'
    Assert-NoticeTest ((@($list.'サブスクリプション名') -join ',') -match '^dev-1,dev-2,dev-appservice-1,stg-1,prod-1,') '日程の順、CSVの行の順に並んでいません。'
    $prod43 = @($list | Where-Object 'サブスクリプション名' -eq 'prod-43')[0]
    $prod44 = @($list | Where-Object 'サブスクリプション名' -eq 'prod-44')[0]
    Assert-NoticeTest ($prod43.'日程' -ceq '2/2(火) 14:00〜' -and $prod44.'日程' -ceq '2/9(火) 14:00〜') '本番を43件目と44件目で分けていません。'
    Assert-NoticeTest (@($list | Where-Object '日程' -eq '2/9(火) 14:00〜').Count -eq 2) '本番の2回目に、44件目以降がすべて入っていません。'
    $lockRow = @($list | Where-Object 'サブスクリプション名' -eq 'prod-appservice-lock-1')[0]
    Assert-NoticeTest ($lockRow.'日程' -ceq '2/18(木) 17:00〜' -and $list[-1].'サブスクリプション名' -ceq 'prod-appservice-lock-1') 'ロックありの日程か、最後の行が違います。'
    Assert-NoticeTest (@($list | Where-Object { $_.'サブスクリプション名' -match '^(id|memo)-' }).Count -eq 0) '割り当てていないCSVを読んでいます。'
    Assert-NoticeTest ((([IO.File]::ReadAllBytes($outputPath))[0..2] -join ',') -eq '239,187,191') '一覧がUTF-8 BOM付きではありません。'
    $afterHashes = (Get-ChildItem $scratch -Filter *.csv | Where-Object Name -ne 'notice-list.csv' | Sort-Object Name | ForEach-Object { (Get-FileHash $_.FullName).Hash }) -join ','
    Assert-NoticeTest ($afterHashes -ceq $inputHashes) '元のCSVを書き換えています。'
    $log = Get-Content (Join-Path $scratch 'normal.log') -Raw
    Assert-NoticeTest ($log -match '1/27\(水\) 17:00〜 : 0件' -and $log -match '2/2\(火\) 14:00〜 : 43件' -and $log -match '合計 : 54件') '日程ごとの件数を表示していません。'

    # 同じサブスクリプションが2つの日程にあれば止める。
    $scenario = '重複'
    $keep = Get-Content (Join-Path $scratch 'targets-prod-appservice-names.csv')
    Import-Csv (Join-Path $scratch 'targets-prod-appservice-lock-names.csv') | Export-Csv (Join-Path $scratch 'targets-prod-appservice-names.csv') -Encoding utf8BOM -Append
    Assert-Stopped 'prod-appservice-lock-1' '同じサブスクリプションを止めていないか、名前を出していません。'
    $keep | Set-Content (Join-Path $scratch 'targets-prod-appservice-names.csv') -Encoding utf8BOM

    # 日程を割り当てていない-names.csvに行があれば、通知から漏れるため止める。
    $scenario = '割り当てなし'
    New-NamesCsv 'targets-dev-memo-names.csv' 'memo' 1
    Assert-Stopped 'targets-dev-memo-names\.csv' '割り当てていないCSVの行を止めていないか、ファイル名を出していません。'
    New-NamesCsv 'targets-dev-memo-names.csv' 'memo' 0

    # 本番が1回目の件数に足りなければ止める。
    $scenario = '件数不足'
    New-NamesCsv 'targets-prod-names.csv' 'prod' 40
    Assert-Stopped '40件しかありません' '件数が足りないのに止めていません。'
    New-NamesCsv 'targets-prod-names.csv' 'prod' 45

    # 必要な列がなければ止める。リソースグループ列で確かめる。
    $scenario = '列なし'
    $keep = Get-Content (Join-Path $scratch 'targets-stg-lock-names.csv')
    $rows = @(Import-Csv (Join-Path $scratch 'targets-stg-lock-names.csv'))
    $rows | Select-Object SubscriptionName, StorageAccount, WorkspaceName | Export-Csv (Join-Path $scratch 'targets-stg-lock-names.csv') -Encoding utf8BOM
    Assert-Stopped 'ResourceGroup 列がありません' '列がないのに止めていません。'
    $keep | Set-Content (Join-Path $scratch 'targets-stg-lock-names.csv') -Encoding utf8BOM

    # 本番を分ける範囲に抜けがあれば止める。2回目の開始を45件目にずらしたツールで確かめる。
    $scenario = '範囲の抜け'
    $gapTool = Join-Path $scratch 'make_notice_list_gap.ps1'
    (Get-Content $Tool -Raw).Replace('First = 44 }', 'First = 45 }') | Set-Content $gapTool -Encoding utf8BOM
    Assert-NoticeTest ((Get-Content $gapTool -Raw) -match 'First = 45 }') '範囲をずらしたツールを作れていません。'
    Assert-Stopped '44件目が、0回' '範囲の抜けを止めていないか、抜けた行を出していません。' $gapTool

    # 割り当てたCSVがなければ止める。
    $scenario = 'CSVなし'
    Remove-Item (Join-Path $scratch 'targets-stg-appservice-names.csv')
    Assert-Stopped 'CSVがありません: .*targets-stg-appservice-names\.csv' 'CSVがないのに止めていないか、ファイル名を出していません。'

    "PASS: $scenarioCount シナリオ、$checks 判定。"
}
finally {
    Remove-Item $scratch -Recurse -Force
}
