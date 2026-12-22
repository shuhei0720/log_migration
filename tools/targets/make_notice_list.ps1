#Requires -Version 7.0
param(
    # convert_subscription_names.ps1が作った-names.csvを移したフォルダ。
    [string]$Directory = (Join-Path $PSScriptRoot '../../migration/generated/names'),
    # 書き出すCSV。名前の先頭をtargetにしないことで、移行用のCSVと区別する。
    [string]$OutputPath = (Join-Path $Directory 'notice-list.csv')
)
$ErrorActionPreference = 'Stop'
# 準備：日程ごとに、読む-names.csvを並べる。
# 本番のApp Serviceなしは、手で2つに分けたCSV（prod1・prod2）を、それぞれ1回目・2回目にする。
$schedule = @(
    @{ Time = '1/19(火) 14:00〜'; File = 'targets-dev-names.csv' }
    @{ Time = '1/20(水) 17:00〜'; File = 'targets-dev-appservice-names.csv' }
    @{ Time = '1/26(火) 14:00〜'; File = 'targets-stg-names.csv' }
    @{ Time = '1/27(水) 17:00〜'; File = 'targets-stg-appservice-names.csv' }
    @{ Time = '2/2(火) 14:00〜'; File = 'targets-prod1-names.csv' }
    @{ Time = '2/9(火) 14:00〜'; File = 'targets-prod2-names.csv' }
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
foreach ($fileName in @($schedule.File)) {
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
# 2. 日程の順に、CSVの行の順で一覧へ加える。
# 同じサブスクリプションが2回出てくる場合は止める。
# ---
$list = [System.Collections.Generic.List[object]]::new()
foreach ($slot in $schedule) {
    $rows = $csvRows[$slot.File]
    for ($index = 0; $index -lt $rows.Count; $index++) {
        $list.Add([pscustomobject][ordered]@{
                '日程'                 = $slot.Time
                'サブスクリプション名' = $rows[$index].SubscriptionName
                'リソースグループ'     = $rows[$index].ResourceGroup
                'ストレージ'           = $rows[$index].StorageAccount
                'ログアナ'             = $rows[$index].WorkspaceName
            })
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
