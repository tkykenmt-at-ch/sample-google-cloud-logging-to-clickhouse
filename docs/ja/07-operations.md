# 運用

[English](../en/07-operations.md) | 日本語

日常の運用で行う変更は、主にノイズの除外条件の追加、L2 の新規作成と作り替え、L3 の追加です。
L1 は LogEntry の共通項目を列に、個別の内容を属性に保存するため、ログの種類が増えても L0 と L1 を作り直すことはほとんどありません。
L0 と L1 の作り直しと切り替えは、復旧や構成の見直しのときだけ使うので、付録に分けています。

各手順の SQL ひな型は `sql/runbooks/` にあります。
数値と条件は [検証記録](09-findings.md) にあります。

## 日常の確認

パイプの状態表示は、Failed になるまで処理の停滞を示しません。
次の項目を `verify/checks.sql` で定期的に確かめます。

| 確認項目 | `verify/checks.sql` | 異常の目安 | 対処 |
|---|---|---|---|
| 経路全体の欠損 | 9 番と Cloud Monitoring の `logging.googleapis.com/exports/log_entry_count` | シンクの送出件数との差が 1% を超える（平常時は 0.1% 未満） | パイプの状態、Pub/Sub の滞留、シンクの送出エラーを確かめる |
| 処理が停滞したバッチ | 2 番 | 0 より大きい | [トラブルシューティング](08-troubleshooting.md) の「MV のエラーの検知と復旧」 |
| 失敗した INSERT | 6 番 | 1 件以上 | [トラブルシューティング](08-troubleshooting.md) の「MV のエラーの検知と復旧」 |
| 取り込めなかったメッセージ | 10 番（ClickPipes のエラーテーブル `gcl_landing_v1_clickpipes_error`、保持 7 日） | 1 件以上（L0 には仮想列だけを入れるので、平常時は 0 件） | `error_msg` で原因を確かめる。メッセージ全体が `record_value` に残り、環境（プロジェクト）は `logName` から分かる |
| 取り込みの遅れ | 1 番 | p99 が 10 秒を超えて増え続ける | [トラブルシューティング](08-troubleshooting.md) の「取り込みが遅れる」 |
| 重複 | 3 番 | 障害や一時停止の後に増えた | 検索側で除くか、付録 A2 で該当日を作り直す |
| パイプの状態 | `clickhousectl cloud clickpipe get <service id> <pipe id>`（パイプの ID は `terraform output clickpipe_id`） | Failed | [トラブルシューティング](08-troubleshooting.md) の「MV のエラーの検知と復旧」 |

```bash
export CH_SERVICE_ID=<service id>
python3 tools/chq.py verify/checks.sql
```

## 監視とアラート

ClickPipes の通知（メール、コンソール、Slack）は、パイプの失敗や問題のときに届きます（[通知](https://clickhouse.com/docs/products/cloud/features/monitoring/notifications)）。
処理が追いつかないだけではパイプは Running のままなので、遅れは次のどちらかで監視します。

- Cloud Monitoring で、管理サブスクリプションの `oldest_unacked_message_age_by_region` にアラートを設定する
- Prometheus のエンドポイントから `ClickPipes_Latency` を取り込み、利用中の監視ツールでアラートを設定する

## 手順の選び方

| 目的 | 手順 | SQL | パイプの停止 |
|---|---|---|---|
| 大量に発生し、個別に確認する必要性が低いログを外す | ノイズの除去と、ログの種類に依存しない整形 | `sql/runbooks/07_add_noise_rule.sql` | 不要 |
| L1 で満たせない要件のあるログを型付きの列にする。既存の L2 を作り替える | L2 の新規作成と作り替え | `sql/runbooks/08_add_or_rework_l2.sql`、例 `sql/examples/` | 不要 |
| 長い期間の推移を速く見る。集計だけ長く残す | L3 の追加 | `sql/runbooks/09_add_l3.sql`、`09_add_l3_backfill.sql` | 不要 |
| MV が例外を出している。パイプが Failed になった | [トラブルシューティング](08-troubleshooting.md) の「MV のエラーの検知と復旧」 | `sql/runbooks/05_mv_failure.sql` | ― |
| 取り出す列を増やす | 付録 A1 | `sql/runbooks/01_add_column.sql` | 不要 |
| 解析の誤りを直し、過去日も直す | 付録 A2 | `sql/runbooks/02_rebuild_partition.sql` | 不要 |
| 型、ORDER BY、パーティション、エンジンを変える | 付録 A3 | `sql/runbooks/03_blue_green.sql` | 不要 |
| パイプの設定を変える（作成後に変えられないもの） | 付録 A4 | `sql/runbooks/04_pipe_swap.sql` | 不要（並走） |
| `_publish_time` を持たない既存の取り込みから移る | 付録 A5 | `sql/runbooks/06_migrate_legacy_pipeline.sql` | 不要（並走） |
| シンクを作る前に Cloud Logging に保存されていたログも入れる | 既存ログのバックフィル（任意） | `sql/runbooks/10_backfill_from_gcs.sql` | 不要 |
| 量が多く、数秒で届く必要のないログを Cloud Storage 経由に移す。Pub/Sub 経由に戻す | 一部のログを Cloud Storage 経由に移す、Pub/Sub 経由に戻す（任意） | `sql/runbooks/11_move_subset_to_gcs_route.sql` | 不要 |

多くの手順で「境界時刻 T」を使います。
T は `_publish_time`（Pub/Sub の公開時刻）で決め、作業時刻の数分先にします。
T より前と T 以降を新旧の MV で分担するので、境界では取りこぼしも二重取り込みも起きません。
「一部のログを Cloud Storage 経由に移す、Pub/Sub 経由に戻す」だけは、T を LogEntry の `timestamp` で決め、シンクのフィルタと MV で分担します。

## 「無停止」の定義

読み取り、取り込み、完全性を分けて扱います。

| 目標 | 意味 | 本サンプルの手順で確かめた範囲 |
|---|---|---|
| 読み取り継続性 | ClickStack と SQL の検索が止まらない | 読み取り先の切り替えはビューの置き換えかソース設定の変更で行い、停止はない |
| 取り込み継続性 | ClickPipe を止めない | 列追加、パーサ修正、Blue/Green、パイプ差し替えのいずれも、パイプを止めずに完了した |
| 完全性 | 受け取ったメッセージを失わず、二重に数えない | 送信した全メッセージ ID と L1 を突き合わせ、欠損 0、`MessageId` の重複 0 を確認した |

完全性の確認は、L0 の保持期間（と、管理サブスクリプションに残る 7 日）の範囲でしか行えません。
保持期間を過ぎたデータは、作り直しも照合もできなくなります。

## ノイズの除去と、ログの種類に依存しない整形

### ノイズは MV で除外し、件数だけ残す
大量に発生し、個別に確認する必要性が低いログは、MV1 の `WHERE` で L1 から外すのを基本にします。
同じ条件の行を、別の MV（`sql/50_noise_rollup_v1.sql`）で分ごとの件数として残します。
どのログがノイズになるかは環境で変わります。
検証環境では Kubernetes の Lease 更新の監査ログでした。
除外条件を追加する手順のひな型は `sql/runbooks/07_add_noise_rule.sql` です。

- L0 には生の行が保持期間のあいだ残るので、除外条件を取り消す場合は、L0 から作り直せます。
- 件数は残るので、更新が止まった（コントローラーが停止した）ことはグラフで見えます。
- MV で外しても、Pub/Sub と ClickPipes の転送量は減りません。
  量が多く ClickHouse で検索しないログは、シンクのフィルタで除外することもできます（Cloud Logging 側にも残る `_Required` 行きのログなど）。
  その場合は件数も残りません。
  検証環境の Lease 更新は、Pub/Sub に送った量の 59% でしたが、金額に換算すると GKE クラスタ 1 つあたり月に約 $3 でした（[検証記録](09-findings.md) の「Pub/Sub の課金対象量」）。

除外条件の切り替えには、ほかの手順と同じく `_publish_time` の境界 T を使います。
集計の MV は `_publish_time >= T` の行だけを数え、MV1 は `_publish_time >= T` の行だけを外します。
検証環境の 1 日分（2026-10-04）では、集計された件数と、L0 にある同じ条件の行の数がどちらも 2,103,762 件で一致し、L1 には 0 件でした。

### ログの種類に依存しない整形は MV1 に入れる
- JSON のキーが `msg` のログ（istio、cilium など）は、`message` がなければ `msg` を Body にする。
- `key="value"` 形式の本文（klog や logfmt）は `extractKeyValuePairs` で分解し、`kv.*` 属性に入れる。
  `latency` は `kv.latency_ms` としてミリ秒にも直す。

GKE のコンテナログは、ログ収集の段階で JSON の `level` が重大度に変換されていたので、重大度を整形する必要はありませんでした。

## L2 の新規作成と作り替え

L2 は任意です。
次の条件のいずれかに該当する場合にのみ作成します。
どれにも該当しなければ、L1 で検索し、値を取り出して表やグラフにします。

| L2 を作る判断基準 | L2 の前に試すこと |
|---|---|
| 日常的に使う画面で、L1 での応答が目標時間（例：数秒）を超える（L1 の読み取り量は対象期間の行数で決まる） | 対象期間を短くする。L3 の集計を使う |
| 特定の列（監査ログの操作者、ノードプールなど）で頻繁に絞るのに、L1 の並び順では読み取り量が減らない | その値を L1 の並び順に含まれる列（ServiceName など）で表現できるか検討する |
| 時刻や数値の計算を毎回の検索で記述する負担が大きい、または間違えやすい。アラートの条件に使う | ダッシュボードのタイルに式を一度だけ書く |
| 保持期間、閲覧権限、削除の扱いを種類ごとに分けたい | なし（L2 で分ける） |
| 重複を除いた結果や、最新の状態だけが欲しい | 検索時に `LIMIT 1 BY` を使う |

一度きりの調査、量の少ないログ、内容の形式が安定していないログには作りません。
先に L1 だけで同じ表やグラフを作り、L2 がそれと同じ結果を返すことを確かめます。

**新規作成**

1. 型付きテーブルと、L0 から該当ログだけを読む MV を作る（MV は `_publish_time >= T`）。
2. T を過ぎたら、T より前の分を、L0 からメッセージごとに 1 行にしてバックフィルする（`LIMIT 1 BY` の式は `sql/runbooks/08_add_or_rework_l2.sql`）。
3. ClickStack にログソースとして登録し、ダッシュボードのタイルの参照先を切り替える。

L2 は L0 を読むので、MV1 のノイズの除外条件を L2 の MV にも書きます。
L1 には手を付けないので、全体の検索には影響しません。

**再構築**（列の追加、並び順の変更）

1. 版番号を上げた名前で、新しいテーブルと、L0 から読む境界付きの MV を作る（`_publish_time >= T`）。
2. T より前の分を L0 からバックフィルする。
   L0 に残っていない古い分は、旧 L2 から、L0 の最古の公開時刻より前の範囲だけを、列を変換して写す。
3. ClickStack のソースを新しいテーブルに切り替える。
   ロールバック期間を過ぎたら、旧 MV と旧テーブルを削除する。

手順のひな型は `sql/runbooks/08_add_or_rework_l2.sql`、例は `sql/examples/l2_audit_events_v1.sql`（ハンズオンで使う）と `sql/examples/l2_gke_upgrades_v1.sql` です。
L2 は L0 から作るので、遡れるのは L0 の保持期間の分だけです。
それより古い分は、作り替えのときに旧 L2 から、L0 の最古の公開時刻より前の範囲だけを写します。

## L3 の追加

長期間の推移を示すグラフを高速化したい場合や、個々のログより集計結果を長く保持したい場合に、L1 や L2 を元に集計テーブル（L3）を追加します。
`sql/40_rollup_1m_v1.sql` の分単位の件数も L3 の一つです。

1. 集計テーブルと、L1（または L2）から読む MV を作る（MV は `PublishTime >= T`）。
2. T を過ぎたら、T より前の分を同じ GROUP BY の `INSERT ... SELECT` でバックフィルする。
3. 新しいデータが追加されない範囲で、L3 の合計と元の表の件数が一致することを確かめる。
4. ClickStack の SQL タイルの参照先を L3 に切り替える。

MV は INSERT のときしか動かないので、過去分は同じ GROUP BY の `INSERT ... SELECT` でバックフィルします。
元の表でパーティション操作（付録の手順）をしたときは、L3 の同じ範囲も作り直します。
手順のひな型は `sql/runbooks/09_add_l3.sql`（集計テーブルと MV）と `sql/runbooks/09_add_l3_backfill.sql`（T を過ぎてから実行するバックフィルと照合）です。

## 避ける操作

| 操作 | 26.6.1 で観察した結果 |
|---|---|
| MV の書き込み先を `EXCHANGE TABLES` | MV は元の物理テーブル（交換後は別の名前）に書き続けた |
| MV の読み取り元を `EXCHANGE TABLES` | MV は名前に追従し、新しくその名前を持ったテーブルへの INSERT で発火した |
| MV の読み取り元を `RENAME TABLE` | 旧名と新名のどちらへ INSERT しても、MV はエラーを出さずに発火しなくなった |

26.5 の開発版には、`EXCHANGE` の後に MV が発火しなくなる不具合もありました（[ClickHouse#105021](https://github.com/ClickHouse/ClickHouse/issues/105021)、修正済み）。
`EXCHANGE` を使ってよいのは、MV にもパイプにもつながらない参照専用のテーブルに限ります。

このほか、次の操作も避けます。

- MV を DROP して作り直す（その間の INSERT が MV を通らない）
- MV の SELECT をそのまま `INSERT ... SELECT` に使う（列が位置で対応付けられて値がずれる）
- L0 を重複除去なしで作り直しの元にする（再配信の重複が L1 に戻る）

## 鍵から Workload Identity へ切り替える

ClickPipes は、鍵ファイルの代わりに Workload Identity（Beta）で Pub/Sub を読めます（[GCP Workload Identity](https://clickhouse.com/docs/integrations/clickpipes/security/gcp-workload-identity)）。
ClickPipes がサービスごとに管理する Google のサービスアカウントに権限を付けるだけで、鍵の作成、保管、ローテーションが要らなくなります。
組織で機能を有効にしてもらう必要があり、ClickHouse Cloud のサービスと ClickPipes が GCP で動いていることが条件です。

**新しく作る場合**は、`terraform.tfvars` に `clickpipes_auth = "workload_identity"` を書いて適用します。
サービスアカウントと鍵は作られず、権限を付ける相手は `terraform output clickpipes_service_account` で確かめられます。

**動いているパイプを切り替える場合**は、パイプを作り直さずに認証方式だけを変えられます。
検証では、同じパイプと同じ管理サブスクリプションのまま Running が続き、取り込みは途切れませんでした（[検証記録](09-findings.md) の「Workload Identity」）。

**Terraform で管理している場合**は、`terraform.tfvars` に `clickpipes_auth = "workload_identity"` を書いて適用するだけです（ClickHouse の Terraform プロバイダ v3.37.0 以降）。
適用の順序は、Workload Identity 用のロールの付与、パイプの更新、古い鍵とロールの付与とサービスアカウントの削除です。
古い 3 つのリソースに `create_before_destroy` を付けてあるので、パイプが新しい認証に変わるまで鍵は消えません。

- v3.36.0 以前のプロバイダでは、パイプの更新が `format is immutable for Pub/Sub sources` で失敗します（[#745](https://github.com/ClickHouse/terraform-provider-clickhouse/issues/745)、v3.37.0 で修正）。
  `terraform/terraform.tf` は v3.37.0 以降を求めるので、`terraform init -upgrade` で上げてから適用します。
- 2026-10-08 より前のこのリポジトリで作った環境は、state に `create_before_destroy` が入っていません。
  その場合は古い鍵とロールの付与が先に消え、パイプが更新されるまで約 20 秒の間が空きます。
  検証では、パイプは Running のまま更新を迎え、Provisioning を経て Running に戻りました。
  その間のメッセージは管理サブスクリプションに残り、欠損はありませんでした（[検証記録](09-findings.md) の「Workload Identity」）。

**Terraform を使わない場合**は、API で認証方式だけを変えます。

1. サービスの情報（`GET /v1/organizations/<org>/services/<service>/clickpipes/context`）で、`gcpWorkloadIdentity` の `supported` と `ready` が true であることと、`principal`（ClickPipes のサービスアカウント）を確かめる。
2. カスタムロールを `serviceAccount:<principal>` にプロジェクト単位で付け、1 分ほど待つ。
3. パイプに認証方式だけを送る。

   ```bash
   curl -u "$KEY_ID:$KEY_SECRET" -X PATCH -H "Content-Type: application/json" \
     -d '{"source": {"pubsub": {"authentication": "SERVICE_ACCOUNT_WORKLOAD_IDENTITY"}}}' \
     "https://api.clickhouse.cloud/v1/organizations/$ORG_ID/services/$SERVICE_ID/clickpipes/$PIPE_ID"
   ```

4. 数分間、パイプの状態と L0 への取り込みを確かめてから、古いサービスアカウントの鍵とロールの付与を削除する。

`clickhousectl` は 0.5.0 から Workload Identity のパイプを作れます（0.6.1 で Pub/Sub とオブジェクトストレージのパイプを作れることを確かめました。0.4.2 では作れませんでした）。

## 保持期間を変える

`landing_ttl_days` と `logs_ttl_days` はテーブルの作成時にだけ使われます。
作成後に変えるときは、テーブルごとに `MODIFY TTL` を実行し、`terraform.tfvars` の値も合わせておきます。

```sql
ALTER TABLE gcl.gcl_landing_v1 MODIFY TTL toDateTime(_publish_time) + INTERVAL 14 DAY;
ALTER TABLE gcl.gcl_logs_v1    MODIFY TTL toDateTime(Timestamp) + INTERVAL 400 DAY;
ALTER TABLE gcl.gcl_logs_1m_v1 MODIFY TTL Minute + INTERVAL 400 DAY;
ALTER TABLE gcl.gcl_noise_1m_v1 MODIFY TTL Minute + INTERVAL 400 DAY;
```

どのテーブルも `ttl_only_drop_parts = 1` なので、期限を過ぎた日のパーティションが丸ごと削除されます。
L0 を短くすると、作り直しと照合ができる範囲（付録 A2〜A5）も短くなります。

## 本番ログへ切り替える

導入しても、既存の `_Default` バケットへの保存は変わりません。
シンクは独立にログを評価するので、Pub/Sub へのシンクを足しても `_Default` への保存は続きます。
保存を止めるときは、並走させてから切り替えます。

1. 並走：Pub/Sub へのシンクを追加し、`_Default` への保存も続ける。
2. 突き合わせ：シンクの送出件数と ClickHouse の取り込み件数を比べ（「日常の確認」の経路全体の欠損）、ClickStack で日常の検索ができることを確かめる。
3. 棚卸し：`_Default` に保存されたログを利用する機能を洗い出し、ClickStack へ移すか、そのログだけ `_Default` に残すかを決める（[設計](01-design.md) の「_Default バケットへの保存を止めると変わるもの」）。
4. 切り替え：`_Default` のシンクに除外フィルタを入れるか、シンクを無効にして、新しいログを `_Default` に入れないようにする。
   フィルタを外せば戻せる。

`_Default` のシンクは、このリポジトリの Terraform では管理しません。
切り替えは利用者の環境で定めた手順で行います。

複数のプロジェクトのログをまとめる場合は、シンクを組織かフォルダに作り、`includeChildren` を有効にします（[集約シンク](https://cloud.google.com/logging/docs/export/aggregated_sinks)）。
このリポジトリの Terraform はプロジェクトのシンクだけを作ります。

## 既存ログのバックフィル（任意）

シンクとパイプが運ぶのは、シンクを作った後に届いたログだけです。
それより前に Cloud Logging のログバケットに保存されていたログが ClickHouse でも必要な場合は、Cloud Storage を経由して入れます。
一時的に別のパイプを作っても、過去のログは Pub/Sub に残っていないので取り込めません。

1. 東京など ClickHouse Cloud と同じリージョンに Cloud Storage のバケットを作る。
2. `gcloud logging copy` でログバケットから書き出す（[公式資料](https://cloud.google.com/logging/docs/routing/copy-logs)）。
   フィルタで期間と種類を絞れる。
   実行する人に `roles/logging.admin` と、書き出し先への `roles/storage.objectCreator` が要る。
3. バケットに `roles/storage.objectViewer` を持つサービスアカウントの HMAC キーを作る（ClickHouse の `gcs()` 関数は HMAC キーで読む）。
4. `sql/runbooks/10_backfill_from_gcs.sql` で、書き出したファイルを確かめてから、受信時刻の範囲ごとに L0 へ入れる。
   L0 に入れるので、MV1、ノイズの集計、分単位の集計の MV がふだんの取り込みと同じように動く。
5. 件数を突き合わせ、作業が終わったら HMAC キーとバケットを削除する。

```bash
gcloud logging copy _Default storage.googleapis.com/<bucket> --location=global \
  --log-filter='timestamp>="2026-10-01T00:00:00Z" AND timestamp<"2026-10-04T00:00:00Z"' --project=<project>
gcloud logging operations describe <operation id> --location=global --project=<project>   # state, logEntriesCopiedCount
```

検証の結果（[検証記録](09-findings.md) の「既存ログのバックフィル」）：

- 書き出したファイルは、シンクが送るのと同じ LogEntry の JSON が 1 行に 1 件ずつ並んだ形だった。
  MV1 の解析をそのまま使える。
- 3 時間分（15 万件、116 MB）の書き出しに 76 分かかった（うち 10 分は実行待ち）。
  書き出しは時間がかかるので、期間を分けて先に始めておく。
- 取り込みは 1 時間分あたり 2.5 秒だった。
  取り込んだ行はすべて、同じ時間帯にシンク経由で入った L1 の行と一致した。
- `_Default` から書き出すと、`_Required` にだけ保存される Admin Activity と System Event の監査ログは含まれない。
  それらも必要なら `_Required` からも書き出す（`gcloud logging copy _Required ...`）。
  検証では 10 分間分で 16,300 件、23 MB、約 48 分かかり、9 割が Kubernetes の Lease 更新だった。
  ノイズとして L1 から外すログは、書き出しのフィルタで除くと量も時間も減る（件数も残さない場合）。

注意点：

- **シンクの開始時刻の前後**は、シンクから届いた行と重なる。
  その範囲だけ、L0 にある LogEntry の識別子と突き合わせて除く（runbook の Step 4）。
  L1 ではなく L0 と突き合わせるのは、ノイズの行が L1 に入らないため。
  突き合わせないと、ローカルの検証で L1 に 319 件の重複が出て、ノイズの件数も 81 件増えた。
- **L0 の TTL を過ぎた古いログ**は、L0 に書かれて MV も動くが、直後に TTL の処理でパートごと消える（Cloud 26.6 では INSERT の 0.1 秒後、clickhouse local 26.7 では 3 秒以内。MV の宛先には全行が入った）。
  そのため、バックフィルした範囲の作り直しに L0 は使えない。
  確認が済むまで Cloud Storage のファイルを残し、作り直すときはそこから入れ直す。
- 取り込んだ行の `MessageId` は空、`PublishTime` は `receiveTimestamp` になる（付録 A5 と同じ扱い）。

## 一部のログを Cloud Storage 経由に移す、Pub/Sub 経由に戻す（任意）

Pub/Sub を経由する経路はログを数秒で届けますが、公開と配信の料金が量に比例します（[費用の見積もり](03-cost.md)）。
量が多く、数秒で届く必要のないログ（ファイアウォールのログなど）は、Cloud Storage へのシンクとオブジェクトストレージの ClickPipe で取り込む経路に移せます。
Cloud Logging は Cloud Storage へ 1 時間ごとにファイルを書くので、この経路ではログが届くまでに時間がかかります。
検証では、各時間帯のファイルが次の時間の 7〜10 分に書かれ、行はログの時刻の約 10 分後から 1 時間 10 分後に届きました。
公式資料では、通常 2〜3 時間以内に現れるとされています（[Cloud Storage に転送されたログ](https://cloud.google.com/logging/docs/export/storage)）。

導入のときからこの経路を使うログは、Terraform の `gcs_route_filter` で指定します（[導入](04-setup.md) の手順 5）。
この節の手順は、Pub/Sub 経由で届いているログを、欠損も重複も出さずに後から移すときに使います。
Terraform で作った経路と、この節の手順で作る経路は、同じ名前のテーブルと MV を使うので、1 つのデータベースで併用しません。

この節では、対象のログ（以下、フィルタ F）を境界時刻 T から Cloud Storage 経由に移す手順と、境界時刻 T2 から Pub/Sub 経由に戻す手順を示します。
ほかの手順と違い、T と T2 は LogEntry の `timestamp` で決めます。
シンクのフィルタが判定できるのは LogEntry のフィールドだけで、両方の経路が同じ基準で行を分担する必要があるためです。

```mermaid
flowchart LR
  LR["Log Router"]
  S1["Pub/Sub へのシンク<br/>F かつ T 以降を除外"]
  S2["Cloud Storage へのシンク<br/>F だけを通す"]
  TP["Pub/Sub トピック"]
  B["バケット<br/>1 時間ごとのファイル"]
  CP1["ClickPipe<br/>Pub/Sub"]
  CP2["ClickPipe<br/>オブジェクトストレージ"]
  GL["gcl_gcs_landing_v1<br/>行とファイルのパス"]
  GMV(["gcl_gcs_landing_v1_mv<br/>timestamp が T 以降だけ"])
  L0["gcl_landing_v1<br/>L0"]
  LR --> S1 --> TP --> CP1 --> L0
  LR --> S2 --> B --> CP2 --> GL --> GMV --> L0
```

Cloud Storage から読んだ行は、専用のテーブル `gcl_gcs_landing_v1` と MV を通って L0 に入ります。
L0 から先の MV1、ノイズの集計、分単位の集計は、Pub/Sub から届いた行と同じように動きます。
T より前のログは Cloud Storage のファイルにも入りますが、MV が L0 に通しません。
SQL は `sql/runbooks/11_move_subset_to_gcs_route.sql` です。

T と T2 での分担を、T を 13:30、T2 を 13:55 とした例で示します。
横軸は LogEntry の `timestamp` です。
どの時刻のログも、L0 に届く経路は片方だけで、もう片方ではシンクか MV が止めます。
「シンクの変更」の帯は、左端がシンクを変更する時刻で、右端が境界です。

```mermaid
---
displayMode: compact
config:
  themeCSS: ".sectionTitle, .grid .tick text, .taskTextOutsideRight, .taskTextOutsideLeft { fill: var(--md-default-fg-color, #333); } .vert { stroke: var(--md-default-fg-color, navy); }"
  gantt:
    useWidth: 680
    leftPadding: 150
    rightPadding: 30
    fontSize: 14
    sectionFontSize: 14
    barHeight: 28
    barGap: 8
---
gantt
  dateFormat HH:mm
  axisFormat %H:%M
  tickInterval 20minute
  section 境界
  %% #58; is a colon. A colon in a task name ends the name.
  T 13#58;30 :milestone, t1, 13:30, 0m
  T2 13#58;55 :milestone, t2, 13:55, 0m
  T :vert, v1, 13:30, 0m
  T2 :vert, v2, 13:55, 0m
  section シンクの変更
  15 分以上 :active, c1, 13:10, 13:30
  15 分以上 :active, c2, 13:35, 13:55
  section Pub/Sub 経由
  L0 に届く :p1, 13:05, 13:30
  シンクが除外する :done, p2, 13:30, 13:55
  L0 に届く :p3, 13:55, 14:15
  section Cloud Storage 経由
  MV が通さない :done, g1, 13:05, 13:30
  L0 に届く :g2, 13:30, 13:55
  シンクが通さない :done, g3, 13:55, 14:15
```

### 経路を用意する

1. ClickHouse Cloud のサービスと同じリージョンに Cloud Storage のバケットを作る。
   ファイルを残す期間に合わせて、オブジェクトを削除するライフサイクルを付ける（検証では 3 日）。
2. 通知用の Pub/Sub トピックとサブスクリプションを作り、バケットに `OBJECT_FINALIZE` の通知を設定する。
   オブジェクトストレージの ClickPipe を順不同モードで動かすために使う（[順不同モード](https://clickhouse.com/docs/integrations/clickpipes/object-storage/google-cloud-storage/unordered-mode)）。
   既定のモードは、ファイルが名前の辞書式順序で追加されることを前提にしている。
   Cloud Logging はログの名前ごとのフォルダに書き、遅れて届いたログを前の時間帯の名前の追記ファイル（`An`）に書くので、この前提に合わない（既定のモードでの取りこぼしは試していない）。
   `gcloud storage buckets notifications create` は、Cloud Storage のサービスエージェントにトピックへ公開する権限も付ける（[公式資料](https://cloud.google.com/sdk/gcloud/reference/storage/buckets/notifications/create)）。
3. フィルタ F で Cloud Storage へのシンクを作り、シンクの `writerIdentity` にバケットの `roles/storage.objectCreator` を付ける。
4. ClickPipes のサービスアカウントに、バケットの `roles/storage.objectViewer` と、通知用のサブスクリプションの `roles/pubsub.subscriber`、`roles/pubsub.viewer` を付ける（[公式資料](https://clickhouse.com/docs/integrations/clickpipes/object-storage/google-cloud-storage/overview)）。
   Workload Identity を使う場合、このアカウントは「鍵から Workload Identity へ切り替える」の `principal`。
   検証は Workload Identity で行った（鍵ファイルでの認証は試していない）。
5. 最初のファイルがバケットに書かれるまで待つ。
   空のバケットには継続取り込みのパイプを作れない（`No objects found in the bucket.` で失敗する）。
   検証では、シンクを作った約 1 時間後（次の時間の 7 分）に最初のファイルが書かれた。
   公式資料では、新しいシンクが Cloud Storage へ送り始めるまでに数時間かかることがあるとされている（[シンクの構成](https://cloud.google.com/logging/docs/export/configure_export_v2)）。

```bash
# 1. Bucket. lifecycle.json: {"rule":[{"action":{"type":"Delete"},"condition":{"age":3}}]}
gcloud storage buckets create gs://<bucket> --project=<project> --location=asia-northeast1 \
  --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets update gs://<bucket> --lifecycle-file=lifecycle.json

# 2. Notification topic, subscription, and bucket notification
gcloud pubsub topics create <notify-topic> --project=<project>
gcloud pubsub subscriptions create <notify-sub> --topic=<notify-topic> --project=<project> --ack-deadline=60
gcloud storage buckets notifications create gs://<bucket> \
  --topic=projects/<project>/topics/<notify-topic> --event-types=OBJECT_FINALIZE --payload-format=json

# 3. Cloud Storage sink with filter F, and its writer identity
gcloud logging sinks create <gcs-sink> storage.googleapis.com/<bucket> --project=<project> \
  --log-filter='logName="projects/<project>/logs/compute.googleapis.com%2Ffirewall"'
gcloud logging sinks describe <gcs-sink> --project=<project> --format='value(writerIdentity)'
gcloud storage buckets add-iam-policy-binding gs://<bucket> \
  --member=<writerIdentity> --role=roles/storage.objectCreator

# 4. ClickPipes service account
gcloud storage buckets add-iam-policy-binding gs://<bucket> \
  --member=serviceAccount:<principal> --role=roles/storage.objectViewer
gcloud pubsub subscriptions add-iam-policy-binding <notify-sub> --project=<project> \
  --member=serviceAccount:<principal> --role=roles/pubsub.subscriber
gcloud pubsub subscriptions add-iam-policy-binding <notify-sub> --project=<project> \
  --member=serviceAccount:<principal> --role=roles/pubsub.viewer
```

### Cloud Storage 経由に移す

1. 境界時刻 T を決める。
   T は LogEntry の `timestamp` で、手順 4 で除外フィルタを足す時刻の 15 分以上先にする。
   手順 2 と手順 3 も T までに済ませる。
2. `sql/runbooks/11_move_subset_to_gcs_route.sql` の Step 1 と Step 2 で、Cloud Storage 用のテーブルと、T 以降のログだけを L0 に通す MV を作る。
   パイプは作成した時点の MV を使うので、パイプより先に作る。
3. オブジェクトストレージの ClickPipe を作り、state が Running になるのを確かめる。
   継続取り込みにして通知用のサブスクリプションを指定し（順不同モード）、初期ロードは行わない（Skip initial load）。
   形式は CSV、区切り文字は `\x01` にして、行全体を `_raw_message` 列に入れる。
4. T の 15 分以上前に、Pub/Sub へのシンクに除外フィルタ `F AND timestamp >= "T"` を足す。
   Cloud Storage へのシンクは T より前のログも書き続けるが、MV が L0 に通さない。
5. T を含む時間帯のファイルが取り込まれたら、runbook の Step 4 で確かめる。
   T より前は Pub/Sub 経由の行だけ、T 以降は Cloud Storage 経由の行だけになり、分ごとの件数が Cloud Logging と一致する。

```bash
# 3. Continuous object storage ClickPipe (unordered mode, no initial load)
clickhousectl cloud clickpipe create object-storage <service id> \
  --name <pipe name> --storage-type gcs \
  --source-url "https://storage.googleapis.com/<bucket>/**/*.json" \
  --format CSV --delimiter $'\x01' --compression none \
  --auth SERVICE_ACCOUNT_WORKLOAD_IDENTITY \
  --continuous --queue-url projects/<project>/subscriptions/<notify-sub> --skip-initial-load \
  --database gcl --table gcl_gcs_landing_v1 \
  --column "_raw_message:String" --column "_source_path:String" \
  --field-mapping '{"sourceField":"c1","destinationField":"_raw_message"}' \
  --field-mapping '{"sourceField":"_path","destinationField":"_source_path"}' \
  --replicas 1 --cpu-millicores 125 --memory-gb 0.5 --object-storage-concurrency 1 --json

# 4. Exclusion on the Pub/Sub sink, 15 minutes or more before T
#    <T>: RFC 3339, for example 2026-12-07T13:30:00Z
gcloud logging sinks update <pubsub-sink> --project=<project> \
  --add-exclusion='name=moved-to-gcs,filter=logName="projects/<project>/logs/compute.googleapis.com%2Ffirewall" AND timestamp >= "<T>"'
```

### Pub/Sub 経由に戻す

1. 境界時刻 T2 を決める。
   T2 も LogEntry の `timestamp` で、手順 2 の時刻の 15 分以上先にする。
2. Cloud Storage へのシンクのフィルタを `F AND timestamp < "T2"` に、Pub/Sub へのシンクの除外フィルタを `F AND timestamp >= "T" AND timestamp < "T2"` に、続けて変える。
3. T2 を含む時間帯のファイルが取り込まれたら、runbook の Step 5 で確かめる。
   T 以降 T2 より前は Cloud Storage 経由の行だけ、T2 以降は Pub/Sub 経由の行だけになる。
4. Cloud Storage 経由の経路を使い終えたら、Cloud Storage へのシンクを削除し、続けて Pub/Sub へのシンクから除外フィルタを外す。
   片方だけ行うと、`timestamp` が T 以降 T2 より前で、遅れて届いたログの扱いが変わる。
   シンクだけを削除すると、そのログはどちらの経路にも入らない。
   除外フィルタだけを外すと、両方の経路に入る。
5. パイプ、MV とテーブル（runbook の Step 6）、バケットの通知、通知用のトピックとサブスクリプション、バケットを削除する。

```bash
# 2. Bound both sinks at T2 (<T>, <T2>: RFC 3339, for example 2026-12-07T13:55:00Z)
gcloud logging sinks update <gcs-sink> --project=<project> \
  --log-filter='logName="projects/<project>/logs/compute.googleapis.com%2Ffirewall" AND timestamp < "<T2>"'
gcloud logging sinks update <pubsub-sink> --project=<project> \
  --update-exclusion='name=moved-to-gcs,filter=logName="projects/<project>/logs/compute.googleapis.com%2Ffirewall" AND timestamp >= "<T>" AND timestamp < "<T2>"'

# 4. Remove the Cloud Storage route
gcloud logging sinks delete <gcs-sink> --project=<project>
gcloud logging sinks update <pubsub-sink> --project=<project> --remove-exclusions=moved-to-gcs
```

検証の結果（[検証記録](09-findings.md) の「一部のログの経路の切り替え」）：

- T と T2 をまたぐ 62 分間で、対象のログの L1 の行（10,856 行）は Cloud Logging のログ（10,856 件）とすべて一致した。
  重複はなく、件数が違う分もなかった。
- T より前の 5,922 行はすべて Pub/Sub 経由、T 以降 T2 より前の 3,822 行はすべて Cloud Storage 経由、T2 以降の 1,112 行はすべて Pub/Sub 経由だった。
  境界の反対側に入った行はなかった。
- T を含む時間帯のファイルには、時間の途中でシンクのフィルタを変えても、その時間帯の T2 より前のログがすべて入っていた（9,744 件）。
  MV はそのうち T 以降の 3,822 件を L0 に通した。
- ファイルは次の時間の 7〜10 分に書かれ、パイプはその 13〜31 秒後に取り込んだ。
- 分単位の集計は L1 の行数と一致した（70 分間、16,718 行）。
  経路を変えないログは、毎分 62 行のまま届いた。
- シンクの作成やフィルタの変更がすべてのログに効くまでに、5 分 32 秒から 6 分 45 秒かかった。
  その間は、一部のログが変更前の設定で扱われた。
  T と T2 を 15 分以上先にするのはこのため。
- 経路の片付け（手順 4）では、Cloud Storage へのシンクの削除と除外フィルタの解除を約 2 秒の間に続けて行った。
  その前後の 34 分間で、対象のログの L1 の行（6,374 行）は Cloud Logging のログ（6,374 件）とすべて一致し、重複はなかった。
  T 以降 T2 より前の時刻で、遅れて届いたログはなかった。

注意点：

- **パイプは、作成した時点（または再開した時点）の MV を使う。**
  オブジェクトストレージのパイプは、テーブルと MV の写しに書いてからパーティションを移す。
  MV を後から作ったり変えたりしたときは、パイプを停止して再開する。
- **Cloud Storage 用のテーブルは一時的な置き場**で、1 日で消える。
  調べるときは L0 か L1 を見る。
- **シンクの変更は T と T2 の 15 分以上前に行う。**
  公式資料では、シンクの変更が反映されるまで数分かかることがあるとされている（[シンクの構成](https://cloud.google.com/logging/docs/export/configure_export_v2)）。
  境界が変更の直後にあると、境界の前後のログが両方の経路に入るか、どちらにも入らない。
- **Pub/Sub へのシンクの除外フィルタは、そのトピックを読むすべての購読者に効く。**
  同じトピックをほかの用途でも読んでいる場合は、対象のログがそちらにも届かなくなる。
- **通知が溜まっていたファイルは、初期ロードを行わない設定でも取り込まれる。**
  検証では、パイプを作る前に書かれた 2 つのファイルが、作成の約 1 分後に取り込まれた。
  T より前のログなので、MV は L0 に通さなかった。
- **遅れて届いたログ**は、どちらの経路でも `timestamp` で振り分けられる。
  Cloud Storage では、前の時間帯の名前の追記ファイル（`An`）に書かれる。
  検証では追記ファイルは書かれなかったので、Cloud Storage 経由の経路を片付けるまでに待つ時間は確かめていない。
- MV の境界は T の 1 つだけ。
  対象のログを後から増やす手順や、もう一度移す手順は試していない。
- Cloud Storage 経由の行の `MessageId` は空、`PublishTime` は `receiveTimestamp` になる（付録 A5 と同じ扱い）。
- `clickhousectl` 0.6.1 では、`--managed-table false` を付けるとパイプを作れなかった。
  このオプションを付けなければ、既存のテーブルを宛先にできる。

## 付録：L0 と L1 の作り直しと切り替え（復旧用）

L1 は共通項目を列として定義し、個別の内容を属性として保存するため、作り直すことはほとんどありません。
次の手順は、解析の誤りを直すとき、L1 の型や並び順を変えるとき、パイプそのものを替えるとき、既存の取り込みから移るときに使います。

### A1 派生列の追加

書き込み先に `ADD COLUMN` してから、MV を `ALTER TABLE ... MODIFY QUERY` で差し替えます。
順序を逆にすると、MV が存在しない列を作ることになります。

`MODIFY QUERY` は SELECT 全体を置き換えるので、MV の SELECT 全文を Git で管理します。
差し替えの時点を後から追えるよう、`ParserVersion` を上げます。
検証では、1 回の INSERT の中で新旧の版が混ざることはありませんでした。

既存の行の新しい列は既定値のままです。
過去のデータにも値が必要な場合は、L0 の保持期間内に限り、A2 で作り直します。
400 日分のデータに `MATERIALIZE COLUMN` を実行すると、大量のデータを更新するミューテーションが発生するため、避けます。

### A2 パーサの修正と過去日の作り直し

修正そのものは A1 と同じく `MODIFY QUERY` で行い、修正時刻以降の行から正しくなります。
修正前の日は、L0 から作業用テーブルに作り直し、日単位で `REPLACE PARTITION` します。

- **`REPLACE PARTITION` は下流の MV を発火させません。**
  L1 を置き換えても、分単位の集計テーブルは古い値のままです。
  集計テーブルの同じ日のパーティションも、作り直した行から集計して置き換えます。
- **`INSERT ... SELECT` は列を位置で対応付けます。**
  MV は列を名前で対応付けるので、MV の SELECT をそのまま貼ると列がずれます。
  型が異なれば変換エラーで止まりますが、型が同じ列同士なら値が入れ替わったまま成功します。
  MV の SELECT をサブクエリで包み、外側で書き込み先の列を表の順に並べます。
- **L0 には Pub/Sub の再配信がそのまま残っています。**
  L0 を読む段で、`LIMIT 1 BY` でメッセージごとに 1 行にします。
  `sql/runbooks/02_rebuild_partition.sql` の式は、メッセージ ID のない行（ランブック 10）も分けて残します。
  挟まなかった検証では、8 分間の範囲で 493 件の重複が L1 に戻りました。
- **`REPLACE PARTITION` は対象日の既存データを丸ごと置き換えます。**
  遅延到着が落ち着いた日にだけ使い、当日には使いません。
  遅延到着の分布は `verify/checks.sql` の 4 番で測れます。

### A3 型、ORDER BY、PARTITION BY、エンジンの変更（Blue/Green）

新しいテーブル `gcl_logs_v2` と、境界時刻 T 以降のデータだけを書き込む MV を作ります。
境界には `_publish_time` を使います。

`_publish_time` は Pub/Sub がメッセージを受け付けた時刻なので、INSERT より必ず前にあります。
新しい MV を T より前に作っておけば、`_publish_time` が T 以降のメッセージはすべて新しい MV の作成後に INSERT されます。
T より前のメッセージは、遅れて届いても旧 MV が旧テーブルへ書きます。
T は作成時刻の 5〜10 分先にします。

LogEntry の `timestamp` は書き込む側が決める値で、遠い過去や未来の時刻も取りうるので、境界には使えません。

バックフィルは作業用テーブルに作ってから `MOVE PARTITION` で移します。
`MOVE PARTITION` は移動先の既存データを消さないので、T 以降の行がすでに入っている日でも使えます。
ただし `MOVE PARTITION` も下流の MV を発火させないので、v2 の集計テーブルには作業用テーブルから集計した行を先に入れます。
遅延到着のログは過去の日付のパーティションに入るので、作業用テーブルにできたパーティションをすべて移します。
検証でも、T より前の約 20 分間のログをバックフィルした範囲が 2 日のパーティションにまたがりました。

型や列を変える場合、バックフィルの元は L0 にします（保持期間内に限ります）。
旧テーブルから変換すると、旧テーブルにない値は作れません。

読み取り先は、ClickStack ではソース設定のテーブル名で、SQL の利用者には名前を固定したビュー（`CREATE OR REPLACE VIEW gcl.logs`）で切り替えます。
ビュー経由でも、主キーとテキストインデックスによる絞り込みが使われました。

旧 MV を止めるまでは旧テーブルにも書き込みが続くので、読み取り先を戻すだけでロールバックできます。
その間は書き込みが二重になり、挿入の CPU とストレージが増えます。

### A4 ClickPipe 自体の変更

作成後に変えられない設定（サブスクリプションのフィルタなど）を変えるときは、新しいパイプを作って並走させます。
新しいパイプは新しいサブスクリプションを作り、そこには全メッセージのコピーが届きます。

新しいパイプは境界時刻 T2 より前に、開始位置 latest で作ります。
Terraform では、`clickhouse_clickpipe.gcl` を複製して名前と宛先のテーブル（`gcl_landing_v2`）を変えたリソースを足します。
新しいサブスクリプションは作成後に公開されたメッセージをすべて受け取るので、T2 以降の分は取りこぼしません。

Pub/Sub トピックのメッセージ保持は、既定では有効にしません。
保持を有効にすると、公開された全メッセージに保持期間分の保管料（$0.27/GiB・月）がかかります（1 日 1.5 TiB を 7 日保持すると月 約 $2,900）。
再処理に使う元データはすでに L0 に保存しているので、役割も重なります。

新しいパイプの作成が T2 に間に合わなかったときだけ、`--seek-type timestamp` で T2 より前の時刻から読み直させます。
検証では、指定した時刻ちょうどから読み始めました。
この場合は作業を始める前に短い保持（例：1 日）を有効にし、終わったら外します。
保持を有効にする前のメッセージには Seek できません。

手順は Blue/Green と同じく境界時刻 T2 で分担します。
旧着地テーブルを読む MV（MV1、ノイズの集計、L2 の MV）のそれぞれについて、新しい着地テーブルから T2 以降のデータを書き込む MV を作り、旧 MV は `MODIFY QUERY` で T2 より前に絞ります。
MV1 だけを移すと、旧パイプを止めた時点でノイズの集計と L2 が止まります。
ひな型の `{{L1}}` は、導入直後なら `gcl_logs_v1`、A3 の後なら `gcl_logs_v2` です。
Seek で遡った場合、その分には重複が混ざりますが（検証では 500 件）、すべて T2 より前なので境界条件によって除外されます。

旧パイプは、旧着地テーブルが T2 を越え、処理が停滞したバッチがないことを確かめてから止めます。
削除はロールバック期間の後にします。

### A5 `_publish_time` を持たない既存パイプラインからの移行

旧着地テーブルに `_message_id` と `_publish_time` がない場合、境界時刻で分担する A3 と A4 は使えません。
代わりに、LogEntry の識別子 `(logName, insertId, timestamp)` と、`_publish_time` の代用としての `receiveTimestamp` で切り替えます。
実ログでは、`receiveTimestamp` から Pub/Sub の公開までの差は 0.2〜2.4 秒でした。

1. 同じトピックに新しいパイプを `--seek-type latest` で作り、新しい構成で取り込みを開始する。
   最初に届いた `_publish_time` を T_new とする。
2. 旧着地テーブルのうち、`receiveTimestamp` が T_new の 10 分前より古い行を、新しいパーサでバックフィルする。
   旧着地テーブルにも再配信の重複があるので、LogEntry の識別子で除く。
3. 残りの前後 20 分ほどは、新しいパイプが書いた行と識別子で突き合わせ、ない行だけを入れる。
4. 新旧が並走している間に、受信時刻の 1 時間ごとに識別子の集合を突き合わせ、差が 0 であることを確かめる。
5. 読み取り先を切り替え、旧パイプを止める。
   旧テーブルはロールバック期間が過ぎてから削除する。

この手順のバックフィルは L1 への通常の INSERT なので、L1 から読む集計の MV は発火し、分単位の集計テーブルは自動で整合します。
ノイズの集計 MV は L0 を読むので発火しません。
旧着地テーブルのノイズの行は、ひな型の手順で別に数えて入れます。
突き合わせでも、旧着地テーブル側からノイズの行を除きます。

SQL を生成してバックフィルするときは、MV の本文の `FROM` が旧着地テーブルに置き換わったことを生成時に検査します。
検証では置き換えが 1 か所漏れ、別の着地テーブルの行が混入しました。
INSERT の後に `system.query_log` の `tables` 列で読み取り元を確認すると、意図しないテーブルからの取り込みを検出できます。
