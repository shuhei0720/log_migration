#Requires -Version 7.0
param(
    [string]$Directory = (Join-Path $PSScriptRoot '../../migration/generated')
)

# ---
# 準備：フォルダにある、名前の先頭がtargetのCSVを、環境に関係なくすべて対象にする。
# create_targets.ps1が作ったCSVに加え、手で分けたCSV（targets-dev-lock.csvなど）も含む。
# ほかのツールの結果CSV（locks_*.csvなど）は、同じフォルダにあっても読まない。
# 名前に置き換えたCSVは、元の名前に-namesを付けて同じフォルダへ書き出す。元のCSVは変更しない。
# 書き出した-names.csvは、次に実行したときに読まない。
# ---
$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$env:PYTHONIOENCODING = 'utf-8'
$fileNames = @(Get-ChildItem $Directory -File -Filter '*.csv' -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -match '^target.*\.csv$' -and $_.Name -notmatch '-names\.csv$'
    } | Sort-Object Name | ForEach-Object Name)

# ---
# 1. 対象のCSVをすべて読み込む。1つもない場合、またはSubscriptionName列がないCSVがある場合は、何も書き出さずに止める。
# ---
if (-not $fileNames.Count) {
    throw "CSVがありません。先にcreate_targets.ps1を実行してください: $(Join-Path $Directory 'target*.csv')"
}
$csvRows = [ordered]@{}
foreach ($fileName in $fileNames) {
    $path = Join-Path $Directory $fileName
    $header = Get-Content $path -TotalCount 1 -Encoding UTF8
    if ('SubscriptionName' -notin @(([string]$header).Split(',') | ForEach-Object { $_.Trim().Trim('"') })) {
        throw "SubscriptionName列がありません。移行用CSVの見出しを確認してください: $path"
    }
    $csvRows[$fileName] = @(Import-Csv $path -Encoding UTF8)
}

# ---
# 2. サブスクリプション一覧から、各行のSubscriptionName列のIDを名前へ置き換える。
# 移行スクリプト（common.ps1）と同じaz account listの一覧を使い、名前から同じサブスクリプションを引けるか確認する。
# 一覧にないIDが1件でもあれば、何も書き出さずに止める。
# ---
# 日本語の名前もエスケープ表記で受け取り、JSON読込み時に元の文字へ戻す。
# 式の空白は、PowerShellからaz.cmdへ引用符付きで渡し、括弧の誤解釈を防ぐために必要。
$accounts = az account list --all --query 'to_string( @ )' --output tsv --only-show-errors | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) {
    throw 'サブスクリプション一覧を取得できません。'
}
foreach ($fileName in $fileNames) {
    foreach ($row in $csvRows[$fileName]) {
        $subscriptionId = ([string]$row.SubscriptionName).Trim()
        $account = @($accounts | Where-Object id -eq $subscriptionId)
        if ($account.Count -ne 1) {
            throw "$fileName : サブスクリプションが一覧にありません。対象のテナントへaz loginし直してください: $subscriptionId"
        }
        # 同じ名前が複数あると、移行スクリプトは名前から1つに決められない。
        if (@($accounts | Where-Object name -eq $account[0].name).Count -ne 1) {
            Write-Warning "$fileName : 同じ名前のサブスクリプションが複数あります。名前のCSVはtargets.csvに使えません: $($account[0].name) ($subscriptionId)"
        }
        $row.SubscriptionName = $account[0].name
    }
}

# ---
# 3. すべてのCSVを置き換えられたら、-names付きのCSVを書き出す。列と、ほかの列の値は元のCSVのまま残す。
# ---
foreach ($fileName in $fileNames) {
    $path = Join-Path $Directory ($fileName -replace '\.csv$', '-names.csv')
    if ($csvRows[$fileName].Count) {
        $csvRows[$fileName] | Export-Csv $path -Encoding utf8BOM
    }
    else {
        # 0件なら、元のCSVの見出しだけを書き出す。
        Get-Content (Join-Path $Directory $fileName) -TotalCount 1 -Encoding UTF8 | Set-Content $path -Encoding utf8BOM
    }
    Write-Host "$fileName : $($csvRows[$fileName].Count)件 -> $path"
}
