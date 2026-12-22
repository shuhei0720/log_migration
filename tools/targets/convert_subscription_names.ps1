#Requires -Version 7.0
param(
    [Parameter(Mandatory)][ValidateSet('dev', 'stg', 'prod')][string]$Environment,
    [string]$Directory = (Join-Path $PSScriptRoot '../../migration/generated')
)

# ---
# 準備：create_targets.ps1が作った環境のCSV2つ（Webアプリなし・あり）を対象にする。
# 名前に置き換えたCSVは、元の名前に-namesを付けて同じフォルダへ書き出す。元のCSVは変更しない。
# ---
$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$env:PYTHONIOENCODING = 'utf-8'
$Environment = $Environment.ToLowerInvariant()
$fileNames = @("targets-$Environment.csv", "targets-$Environment-appservice.csv")

# ---
# 1. 2つのCSVを読み込む。どちらかがなければ、何も書き出さずに止める。
# ---
$csvRows = [ordered]@{}
foreach ($fileName in $fileNames) {
    $path = Join-Path $Directory $fileName
    if (-not (Test-Path $path -PathType Leaf)) {
        throw "CSVがありません。先にcreate_targets.ps1を実行してください: $path"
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
# 3. すべて置き換えられたら、-names付きのCSVを書き出す。列と、ほかの列の値は元のCSVのまま残す。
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
    Write-Host "$Environment : $($csvRows[$fileName].Count)件 -> $path"
}
