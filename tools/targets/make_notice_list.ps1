#Requires -Version 7.0
param(
    # convert_subscription_names.ps1が作った-names.csvがあるフォルダ。
    [string]$Directory = (Join-Path $PSScriptRoot '../../migration/generated'),
    # 書き出すCSV。名前の先頭をtargetにしないことで、移行用のCSVと区別する。
    [string]$OutputPath = (Join-Path $Directory 'notice-list.csv')
)
$ErrorActionPreference = 'Stop'
# 準備：日程ごとに、読む-names.csvを並べる。
# 本番のApp Serviceなしは、CSVの先頭から43件を1回目、44件目以降を2回目にする。
$schedule = @(
    @{ Time = '1/19(火) 14:00〜'; File = 'targets-dev-names.csv' }
    @{ Time = '1/20(水) 17:00〜'; File = 'targets-dev-appservice-names.csv' }
    @{ Time = '1/26(火) 14:00〜'; File = 'targets-stg-names.csv' }
    @{ Time = '1/27(水) 17:00〜'; File = 'targets-stg-appservice-names.csv' }
    @{ Time = '2/2(火) 14:00〜'; File = 'targets-prod-names.csv'; First = 1; Last = 43 }
    @{ Time = '2/9(火) 14:00〜'; File = 'targets-prod-names.csv'; First = 44 }
    @{ Time = '2/10(水) 17:00〜'; File = 'targets-prod-appservice-names.csv' }
    @{ Time = '2/15(月) 14:00〜'; File = 'targets-dev-lock-names.csv' }
    @{ Time = '2/16(火) 14:00〜'; File = 'targets-stg-lock-names.csv' }
    @{ Time = '2/17(水) 14:00〜'; File = 'targets-prod-lock-names.csv' }
    @{ Time = '2/18(木) 17:00〜'; File = 'targets-prod-appservice-lock-names.csv' }
)

# ---
# 1. 日程に割り当てたCSVをすべて読む。
# CSVがない、または必要な列がない場合は、何も書き出さずに止める。
# 割り当てていない-names.csvに行がある場合も、通知から漏れるため止める。
# ---
$csvRows = @{}
foreach ($fileName in @($schedule.File | Select-Object -Unique)) {
    $path = Join-Path $Directory $fileName
    if (-not (Test-Path $path -PathType Leaf)) { throw "CSVがありません: $path" }
    $header = @(([string](Get-Content $path -TotalCount 1 -Encoding UTF8)).Split(',') | ForEach-Object { $_.Trim().Trim('"') })
    foreach ($column in @('SubscriptionName', 'ResourceGroup', 'StorageAccount', 'WorkspaceName')) {
        if ($column -notin $header) { throw "$column 列がありません: $path" }
    }
    $csvRows[$fileName] = @(Import-Csv $path -Encoding UTF8)
}
foreach ($file in @(Get-ChildItem $Directory -File -Filter '*-names.csv' | Where-Object Name -Match '^target')) {
    if ($file.Name -notin $schedule.File -and @(Import-Csv $file.FullName -Encoding UTF8).Count) {
        throw "日程を割り当てていないCSVに行があります: $($file.FullName)"
    }
}

# ---
# 2. 日程の順に、1行ずつ一覧へ加える。
# CSVの各行がちょうど1回ずつ使われていない場合や、同じサブスクリプションが2回出てくる場合は止める。
# ---
$list = [System.Collections.Generic.List[object]]::new()
$usedCount = @{}
foreach ($slot in $schedule) {
    $rows = $csvRows[$slot.File]
    $first = if ($slot.First) { $slot.First } else { 1 }
    $last = if ($slot.Last) { $slot.Last } else { $rows.Count }
    if ($last -gt $rows.Count) { throw "$($slot.File) は$($rows.Count)件しかありません（$last 件目まで指定）。" }
    for ($index = $first - 1; $index -lt $last; $index++) {
        $usedCount["$($slot.File)#$index"] += 1
        $list.Add([pscustomobject][ordered]@{
                '日程'                 = $slot.Time
                'サブスクリプション名' = $rows[$index].SubscriptionName
                'リソースグループ'     = $rows[$index].ResourceGroup
                'ストレージ'           = $rows[$index].StorageAccount
                'ログアナ'             = $rows[$index].WorkspaceName
            })
    }
}
foreach ($fileName in $csvRows.Keys) {
    for ($index = 0; $index -lt $csvRows[$fileName].Count; $index++) {
        if ($usedCount["$fileName#$index"] -ne 1) {
            throw "$fileName の$($index + 1)件目が、$([int]$usedCount["$fileName#$index"])回使われています。First・Lastの範囲を確認してください。"
        }
    }
}
$duplicates = @($list | Group-Object 'サブスクリプション名' | Where-Object Count -gt 1)
if ($duplicates.Count) {
    throw ('同じサブスクリプションが複数の日程にあります: ' + (($duplicates | ForEach-Object { "$($_.Name)（$($_.Group.'日程' -join '、')）" }) -join ', '))
}

# ---
# 3. Excelで開けるように、BOM付きUTF-8で書き出す。
# 書き出した後に読み戻し、件数が合うことを確かめてから、日程ごとの件数を表示する。
# ---
$list | Export-Csv $OutputPath -Encoding utf8BOM
$written = @(Import-Csv $OutputPath -Encoding UTF8)
if ($written.Count -ne $list.Count) { throw "書き出した件数が合いません: $($written.Count) / $($list.Count)" }
foreach ($time in @($schedule.Time)) {
    Write-Host "$time : $(@($written | Where-Object '日程' -eq $time).Count)件"
}
Write-Host "合計 : $($written.Count)件 -> $OutputPath"
