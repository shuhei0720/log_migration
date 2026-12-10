# 診断設定の変更によるApp Serviceの再起動（検証結果）

2026-12-10

## 結論

- 移行（step1\_copy.ps1・step3\_delete.ps1・rollback.ps1）では、App Serviceは再起動しません。
- App Serviceは、アプリから送るログの種類が変わると再起動します。診断設定の追加・更新・削除のどれでも起こります。
- 送るログの種類が変わらない操作（同じ内容の設定の追加・削除、送信先だけの変更、メトリックだけの設定の追加・削除）では再起動しません。
- 移行は、旧設定と同じ内容の新設定を作ってから旧設定を削除します。切り戻しは、旧設定を戻してから新設定を削除します。どちらも送るログの種類は変わりません。

## 公式ドキュメントの記載

[診断ログの有効化](https://learn.microsoft.com/ja-jp/azure/app-service/troubleshoot-diagnostic-logs)の「ログを Azure Monitor に送信する」に、次のように書かれています。

> 診断設定を追加すると、App Service がアプリ設定をアプリに追加し、それによってアプリの再起動がトリガーされます。

更新・削除については書かれていません。[Microsoft Q&A](https://learn.microsoft.com/en-us/answers/questions/5973602/update-change-azure-linux-web-app-diagnostic-setti)には、既存の設定からログの種類を外して再起動した事例があります。

## 検証結果

| 操作 | 送るログの種類 | 再起動した回数 |
| --- | --- | --- |
| 1件目の追加、最後の削除 | 変わる | 112/112 |
| メトリックだけの設定がある状態で、ログを送る設定を追加・削除 | 変わる | 42/42 |
| 既存の設定でログの種類を外す・戻す | 変わる | 57/63（※） |
| 既存の設定にない種類を送る2件目の追加・削除 | 変わる | 30/42（※） |
| 同じ内容の2件目の追加（step1・切り戻し）、2件のうち1件の削除（step3・切り戻し） | 変わらない | 0/70 |
| 送信先だけの変更 | 変わらない | 0/21 |
| メトリックだけの設定の追加・削除 | 変わらない | 0/126 |

※ WindowsのWebアプリは、監査ログ（AppServiceAuditLogs）の増減では再起動しませんでした。コンソールログ（Functionsは関数ログ）の増減では、すべてのアプリが再起動しました。

再起動したときの影響です。

| アプリの種類 | 再起動が始まるまで | アクセスへの影響 |
| --- | --- | --- |
| Windows（ASP.NET） | 7〜22秒 | なし |
| Windows（ASP.NET、App Serviceログ有効） | 7〜17秒 | なし |
| Windows Functions（Node） | 6〜18秒 | 37回中22回でアクセスが失敗。うち11回は16〜35秒アクセスできない |
| Linux（Python） | 20〜57秒 | 37回中1回、105秒アクセスできない |
| Linux（Python、App Serviceログ有効） | 27〜66秒 | 37回中1回、60秒アクセスできない |
| Linux（カスタムコンテナー） | 17〜96秒 | なし（応答が最大13秒遅れた） |
| Linux Functions（Python） | 20〜67秒 | なし（応答が最大13秒遅れた） |

- WindowsのWebアプリは、新しいプロセスを起動してから入れ替えるため、アクセスは止まりませんでした。
- Linuxは、新しいコンテナーが起動確認に通ってから切り替わります。起動確認が時間切れ（約230秒）になったときだけ、元のコンテナーも止まりアクセスできなくなりました。

## 検証方法

- 2026-12-09〜10に、7種類のアプリで行いました。プランはすべてB1・1台構成です。「App Serviceログ有効」は、App Serviceログ（アプリケーションログ・Webサーバーログなど）を有効にしたアプリです。
- Log Analyticsへ送る診断設定を5分間隔で変更し、同じ地域のコンテナーから各アプリへ1秒ごとにアクセスしました。キャッシュの影響を避けるため、アクセスのたびにURLを変えてno-cacheを付け、アプリは自分のプロセスの起動時刻を返すようにしました。
- 再起動はAzure側の記録でも確かめました。Windowsはプロセスの起動時刻、Linuxはコンテナーのログです。
- 複数台構成と、B1より上のプランは検証していません。

## 自環境での確認手順

移行と同じ操作で、App Serviceが再起動しないことを確かめます。所要時間は約15分です。

本番以外のApp Serviceで、ログを送る診断設定が1件あるものを選びます。PowerShell 7で`az login`を済ませ、アプリのリソースIDを変数に入れます。

```powershell
$id = '/subscriptions/<サブスクリプションID>/resourceGroups/<リソースグループ名>/providers/Microsoft.Web/sites/<アプリ名>'
```

再起動の確認には、次のコマンドを使います。

- Windows：アプリのプロセス（w3wp）の起動時刻を表示します。3列目が`true`の行はKudu用なので見ません。

  ```powershell
  foreach ($p in az rest --method get --url "https://management.azure.com$id/processes?api-version=2023-12-01" --query "value[?properties.name=='w3wp'].properties.id" -o tsv) {
      az rest --method get --url "https://management.azure.com$id/processes/${p}?api-version=2023-12-01" --query "[properties.id, properties.start_time, properties.is_scm_site]" -o tsv
  }
  ```

- Linux：コンテナーを起動した時刻を、新しいものから3件表示します。

  ```powershell
  az rest --method post --url "https://management.azure.com$id/containerlogs?api-version=2023-12-01" 2>$null | Select-String 'Starting container' | ForEach-Object Line | Sort-Object | Select-Object -Last 3
  ```

1. 確認コマンドを実行し、結果を控えます。
2. ポータルでアプリの［診断設定］を開き、［＋ 診断設定を追加する］を選びます。既存の設定と同じログ・メトリックを選び、既存とは別の送信先へ保存します（step1と同じ操作）。
3. 5分待ってから確認コマンドを実行します。
4. ［診断設定］で既存の設定の［設定の編集］を開き、［削除］します（step3と同じ操作）。
5. 5分待ってから確認コマンドを実行します。
6. 元に戻す場合は、削除した設定を同じ内容で作り直してから、手順2の設定を削除します。この順番なら再起動しません。

手順3・5の結果が手順1と同じなら、再起動していません。Windowsは起動時刻が変わらないこと、Linuxは操作後の時刻の行が増えていないことを確かめます。
