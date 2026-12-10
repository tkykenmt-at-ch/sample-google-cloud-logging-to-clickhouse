# 設計

[English](../en/01-design.md) | 日本語

Google Cloud Logging（以下 Cloud Logging）のログを Pub/Sub と ClickPipes で ClickHouse Cloud に取り込み、ClickStack で検索・可視化する構成の設計判断をまとめます。
この構成は一例です。
ログの種類や量、保持要件に合わせて調整します。

> 本書の挙動は ClickHouse Cloud 26.6 と Pub/Sub ClickPipes（Private Preview）で確かめたものです。
> Private Preview の機能は、一般提供（GA）までに挙動や料金が変わることがあります。
> 「（確認済み）」は実機で確かめた挙動、「（公式資料）」は公式の資料による記述（リンク先が出典）、「（PoC で確認）」は利用者の環境で確かめる項目を表します。
> 測定の条件と数値は [検証記録](09-findings.md) にあります。

利用者の環境で決めることと大きさの見積もり方は [計画](02-planning.md)、費用の見積もり方は [費用の見積もり](03-cost.md)、導入の手順は [導入](04-setup.md)、手元と実環境で動かす手順は [ハンズオン](06-hands-on.md)、運用の手順は [運用](07-operations.md) にあります。

## 要点

- **構成**：Cloud Logging のシンクで全ログを Pub/Sub に送り、ClickPipes で ClickHouse Cloud に取り込みます。
  届いたログをそのまま残す L0 と、検索用の L1 の 2 層が必須です。
- **使い方**：ログの種類を問わず L1 に格納できるため、検索、値の取り出し、ダッシュボードはまず L1 で行います。
  種類ごとの型付きテーブル（L2）や集計テーブル（L3）は、L1 で要件を満たせない場合にのみ追加します。
- **費用が下がる条件**：Pub/Sub に送り始めただけでは、Cloud Logging の費用は下がりません。
  下がるのは `_Default` バケットへの保存を止めたときで、止める前に `_Default` のログを利用する機能を洗い出します。
- **大きさ**：Cloud Logging の課金対象の量から流量を出し、ClickPipes のレプリカとサービスの大きさを公式の目安で見積もります。
  ClickPipes の既定（最小の大きさが 1 つ）は検証向けで、本番の量には足りないことがあります。
- **新たにかかる費用**：Pub/Sub の転送料、ClickPipes、ClickHouse Cloud です。
  Pub/Sub の転送料は Cloud Logging が課金しないログにもかかるので、並走中に実測して見積もります（[費用の見積もり](03-cost.md)）。
- **日本語の検索**：本文の全文検索インデックスを 2 文字ずつの区切りにすれば、ClickStack で日本語の語を検索できます。
- **利用者側で決めること**：対象のプロジェクト、ログの種類ごとの保持期間、閲覧できる人の範囲、過去のログの扱いなどです（[計画](02-planning.md)）。

## 全体像

```mermaid
flowchart LR
  CL["Cloud Logging<br/>プロジェクトの全ログ"] -->|"Log Router のシンク"| T["Pub/Sub トピック<br/>メッセージ保持なし"]
  T -->|"管理サブスクリプション"| CP["ClickPipe<br/>仮想列だけを INSERT"]
  subgraph CH["ClickHouse Cloud"]
    direction LR
    L0["L0 着地<br/>受け取ったまま"] -->|"MV で解析"| L1["L1 検索<br/>共通項目は列、中身は属性"]
  end
  CP --> L0
  L1 --> CS["ClickStack<br/>検索とダッシュボード"]
```

```mermaid
flowchart LR
  L0["gcl_landing_v1<br/>L0・保持 7 日"]
  MV1(["gcl_logs_v1_mv<br/>解析、ノイズを除く"])
  L1["gcl_logs_v1<br/>L1・保持 400 日"]
  NMV(["gcl_noise_1m_v1_mv<br/>ノイズだけを数える"])
  N["gcl_noise_1m_v1<br/>ノイズの分単位の件数"]
  RMV(["gcl_logs_1m_v1_mv"])
  L3["gcl_logs_1m_v1<br/>L3・分単位の件数"]
  L2MV(["L2 の MV"])
  L2["L2 型付きテーブル<br/>例 audit_events_v1"]
  L0 --> MV1 --> L1 --> RMV --> L3
  L0 --> NMV --> N
  L0 -.-> L2MV -.-> L2
  classDef opt stroke-dasharray: 5 5
  class L2MV,L2 opt
```

四角はテーブル、丸い箱は MV、点線は任意（L1 で要件を満たせないときだけ作る）です。
L2 の MV は L1 ではなく L0 を読みます。

| 層 | 必須か | 内容 | 運用での変更 | SQL |
|---|---|---|---|---|
| L0 | 必須 | 受信した LogEntry をそのまま保存する。L1・L2 を再構築する際の元データ | ない | `sql/10_landing_v1.sql` |
| L1 | 必須 | LogEntry の共通項目（時刻、重大度、ログ名、リソースなど）は列に、個別の内容は属性に保存する。特定のログ形式を前提にせず、ログの種類を問わず格納できる | ほとんどない | `sql/20_logs_v1.sql`、`sql/30_logs_v1_mv.sql` |
| L2 | 任意 | 特定の種類のログの型付きテーブル | 要件があるときに作る・作り替える | 例 `sql/examples/` |
| L3 | 任意 | L1 や L2 の集計 | 要件がある場合に追加する | `sql/40_rollup_1m_v1.sql` |
| ノイズの件数 | 任意 | L1 から外したログの分単位の件数 | ノイズの除外条件を追加する場合 | `sql/50_noise_rollup_v1.sql` |

## 日々の使い方：まず L1 で

- **検索**：ClickStack の検索窓に語を入れると、本文の全文検索インデックスを使って検索します。
  属性（`audit.principalEmail` など）は「キー:値」で絞り込めます。
- **値の取り出し**：属性から検索時に値を取り出して、表やグラフにできます。
  例えば `extract(LogAttributes['resource'], '/nodePools/([^/]+)')` でノードプール名を、`parseDateTime64BestEffortOrZero(LogAttributes['startTime'])` で時刻を取り出します。
- **ダッシュボード**：GKE のアップグレード通知の表（ノードプール、版、件数、失敗、平均時間）を L1 だけで作ると、型付きテーブルで作った表と同じ結果になりました。
  （確認済み）
- L1 のログソースは、Service Name に `ServiceName`、Severity に `SeverityText`、Body に `Body`、属性に `LogAttributes` と `ResourceAttributes` を割り当てます（`terraform/clickstack.tf`）。
- L2 を作った場合は、別のソースとして登録します。

次の画面は合成ログによる例です。

**日本語の語での検索**：検索窓に「タイムアウト」と入れると、本文にその語を含むログが一覧と件数の推移として表示されます。

![ClickStack で「タイムアウト」を検索した画面](../images/search-ja.png)

**パターン抽出（Event Patterns）**：本文を似た形ごとにまとめ、件数の多い順に並べます。
ノイズの除外条件を決めるときにも使います。

![パターン抽出の画面](../images/patterns.png)

**ダッシュボード**：件数、エラー以上の割合、HTTP のレイテンシ、サービス別・重大度別の推移、特定の語を含むログの一覧を 1 画面に並べた例です（`terraform/clickstack/dashboard.json.tftpl`）。

![ダッシュボードの例](../images/dashboard.png)

### 環境（プロジェクト）と場所（リージョン）で絞る

複数のプロジェクトのログを 1 つのテーブルに入れる場合は、プロジェクトを `LogName` の前方一致で、場所をリソースのラベル（`ResourceAttributes`）で絞り込みます。

- **プロジェクト**：`LogName` が `projects/<プロジェクト ID>/` で始まるかで絞ります（`startsWith(LogName, 'projects/<プロジェクト ID>/')`）。
  `logName` は `projects/`、`organizations/`、`folders/`、`billingAccounts/` のどれかで始まり、書き込み時にプロジェクト番号を使っても、書き出されるときはプロジェクト ID になります（公式資料：[LogEntry](https://cloud.google.com/logging/docs/reference/v2/rest/v2/LogEntry)）。
  集約シンクでも、公式の手順はプロジェクトの絞り込みに `logName:"projects/PROJECT_ID/logs/"` を使っています（公式資料：[aggregated sinks](https://cloud.google.com/logging/docs/export/aggregated_sinks)）。
  末尾の `/` まで含めると、名前の前方が重なる別のプロジェクト（`app-dev` に対する `app-dev2` など）に一致しません。
- **`ProjectId` 列**：`logName` だけから決める列で、集計テーブル（L3 とノイズの件数）も持ちます。
  `projects/` で始まるログはプロジェクト ID、それ以外のログは `organizations/<組織 ID>`、`folders/<フォルダ ID>`、`billingAccounts/<請求先アカウント ID>` になります（プロジェクト ID には `/` を使えないので区別できます）。
  プロジェクトのログでは `ProjectId = '<プロジェクト ID>'` と上の前方一致は同じ行に一致し、`LogName` がない集計テーブルではこの列で分けます。
  リソースのラベル（`resource.labels.project_id`）を使わないのは、ラベルにプロジェクト番号を持つログがあり、同じ環境が ID と番号の 2 つの値に分かれるためです。
  検証環境では、メンテナンス通知（`maintenance.googleapis.com/maintenance_events`、`gke_nodepool` と `gce_instance`）と Apps Script のログで、1 日に約 1.7 万件ありました。
  ラベルの値は Cloud Logging のまま `ResourceAttributes` に残すので、番号が要るときは `ResourceAttributes['project_id']` から読めます（番号を持つのはそのログだけです）。
- **リージョンとゾーン**：列にはそろえず、Cloud Logging のリソースのラベルのまま `ResourceAttributes` に入れています。
  場所を表すキーの名前と粒度は、Cloud Logging がリソースの種類ごとに決めています（公式資料：[Monitored resource types](https://cloud.google.com/logging/docs/api/v2/resource-list)）。
  そろえる処理を MV に持つと、リソースの種類が増えるたびに直す必要があるため、検索時に式で扱います。

検証環境の実ログ（GKE と GCE が中心、1 日分）では、場所のラベルは次のとおりでした。

| リソースの種類（例） | キー | 値の粒度 |
|---|---|---|
| `k8s_container`、`k8s_node`、`k8s_cluster`、`k8s_pod`、`gke_nodepool`、`cloud_run_revision`、`cloud_run_job`、`gcs_bucket` | `location` | リージョン（`asia-northeast1`）またはゾーン（`asia-northeast1-a`。ゾーンクラスタのコンテナなど）。GCS のマルチリージョンは `US` など |
| `gce_instance`、`gce_disk` | `zone` | ゾーン |
| `cloud_function` | `region` | リージョン（公式の一覧による。検証環境の実ログにはなかった） |
| `service_account`、`project`、`pubsub_topic`、`pubsub_subscription`、`audited_resource` | なし | リージョンに属さないリソース |

**ClickStack の検索**では、検索窓を SQL に切り替えて、前方一致で書きます。
GCE は場所を `zone` キーに持つので、リージョン全体を見るときは `location` と並べます。

```sql
startsWith(LogName, 'projects/<project id>/')
  AND (startsWith(ResourceAttributes['location'], 'asia-northeast1') OR startsWith(ResourceAttributes['zone'], 'asia-northeast1'))
```

`LogName` と `ProjectId` はどちらも `LowCardinality` なので、比較は種類の数だけで済みます。
検証環境の 1 日分（約 250 万行）では、`ProjectId = ...` と `startsWith(LogName, ...)` の差は数ミリ秒でした（どちらも並び順に入っていないので、読む量は同じ）。（確認済み）

Lucene（既定の検索）の `キー:値` は部分一致です。
`ResourceAttributes.location:asia-northeast1` はリージョンとそのゾーンに一致して便利ですが、`LogName:<project id>` は名前の一部が重なる別のプロジェクトにも一致するので、プロジェクトの絞り込みには SQL の前方一致を使います。

**SQL とダッシュボード**では、次の式でリージョンにそろえて集計できます（ゾーンは末尾の `-a` などを落とす）。
場所のラベルを持たないリソースは空文字になります。
ClickStack のグラフや表の Group By にも、この式をそのまま書けます。（確認済み）

```sql
SELECT
    ProjectId,
    replaceRegexpOne(coalesce(nullIf(ResourceAttributes['location'], ''), nullIf(ResourceAttributes['zone'], ''),
                              nullIf(ResourceAttributes['region'], ''), ''), '-[a-z]$', '') AS Region,
    count() AS rows
FROM gcl.gcl_logs_v1
WHERE Timestamp > now() - INTERVAL 1 HOUR
GROUP BY ProjectId, Region
ORDER BY rows DESC;
```

リージョンで頻繁に絞る、または集計する場合は、この式を自分の環境の L1 の派生列（[運用](07-operations.md) の付録 A1）や L2 に入れます。

## L2 を作るかどうかの判断

L2 は任意です。
次の条件のいずれかに該当する場合にのみ作成します。
どれにも該当しなければ、L1 で検索し、値を取り出して表やグラフにします。

| L2 を作る判断基準 | L2 の前に試すこと |
|---|---|
| 日常的に使う画面で、L1 での応答が目標時間（例：数秒）を超える | 対象期間を短くする。L3 の集計を使う |
| 特定の列（監査ログの操作者、ノードプールなど）で頻繁に絞るのに、L1 の並び順では読み取り量が減らない | その値を、L1 の並び順に含まれる列（ServiceName など）で表現できるか検討する |
| 時刻や数値の計算を毎回の検索で記述する負担が大きい、または間違えやすい。アラートの条件に使う | ダッシュボードのタイルに式を一度だけ書く |
| 保持期間、閲覧権限、削除の扱いを種類ごとに分けたい | なし（L2 で分ける） |
| 重複を除いた結果や、最新の状態だけが欲しい | 検索時に `LIMIT 1 BY` を使う |

- L1 の読み取り量は、対象期間の行数でほぼ決まります。
  L1 から取り出す表は、1 日分（110 万行）が 0.16 秒、9 日分（1,894 万行）が 0.6 秒でした。
  同じ表を型付きテーブルから作ると 13 ms でした。
  （確認済み）
- 一度きりの調査、量の少ないログ、内容の形式が安定していないログには、L2 を作りません。
- L3 は、長期間の推移を示すグラフを高速化したい場合や、個々のログより集計結果を長く保持したい場合に追加します。

L2 と L3 の作り方は [運用](07-operations.md) にあります。

## 設計の詳細

### 設計の原則

| 原則 | 理由 |
|---|---|
| パイプは生メッセージを L0 に書くだけにし、解析は MV で行う | 解析を変えてもパイプを作り直さずに済む。MV は `MODIFY QUERY` で無停止に差し替えられる |
| 再処理に使う元データは L0 に保存する。Pub/Sub トピックの保持は使わない | L0 は圧縮されるので安い。トピックの保持は全メッセージに保管料がかかり、L0 と役割が重なる |
| MV はすべて `SQL SECURITY DEFINER` で作る | パイプのユーザーが L0 への INSERT 権限だけで済む |
| MV の中では例外を出さない関数だけを使う | 例外が出たバッチは L1 に届かず、放置するとパイプが止まる |
| 境界時刻は `_publish_time`（Pub/Sub の公開時刻）に置く | INSERT より必ず前の時刻なので、新旧の MV の分担に隙間も重なりもできない。LogEntry の timestamp は過去や未来の値を取りうる |
| テーブルと MV は版番号付きの名前にし、RENAME も EXCHANGE も使わない | 名前の付け替えで、MV がエラーを出さずに実行されなくなったり、別のテーブルに書き続けたりする |
| ノイズは MV で除外し、件数だけを残すことを基本とする | L0 から復元でき、件数の推移も確認できる。Cloud Logging 側にも残る大量のノイズは、シンクで除外する選択肢もある |
| L1 は共通項目を列として定義し、個別の内容を属性として保存する。特定のログ形式を前提にしない | ログの種類は事前に特定できない。LogEntry の共通項目は Google が定義しているが、ペイロードの内容はログの種類によって異なる |
| 検索、値の取り出し、ダッシュボードはまず L1 で行う。型付きテーブルは L1 で要件を満たせない場合にのみ追加する | テーブルを増やすほど MV と運用の手間が増える。L1 でも属性から値を取り出して表やグラフを作れる |

### Cloud Logging 側

**シンク**

- 1 プロジェクトなら、シンクのフィルタを `logName:"projects/<project>/logs/"` にしてプロジェクトの全ログを送ります。
  種類の絞り込みは ClickHouse 側で行います。
- 複数のプロジェクトをまとめるなら、組織またはフォルダに集約シンク（[aggregated sink](https://cloud.google.com/logging/docs/export/aggregated_sinks)）を作ります。
  L1 では `ProjectId` で絞り込めます。
- シンクはそれぞれ独立にログを評価するので、Pub/Sub へのシンクを追加しても、既存の `_Default` バケットへの保存はそのまま続きます。
  Log Router の転送そのものに料金はかかりません。
  （公式資料：[ルーティングの概要](https://cloud.google.com/logging/docs/routing/overview)）

**_Default バケットへの保存を止めると変わるもの**

| 機能 | 保存を止めた後（公式資料：[ルーティングの概要](https://cloud.google.com/logging/docs/routing/overview)、[ログベースのアラート](https://cloud.google.com/logging/docs/alerting/log-based-alerts)） |
|---|---|
| Error Reporting | ログバケットに保存されたログしか解析しないので、止めたログのエラーは集計されない |
| ログエクスプローラなど Cloud Logging の検索と分析の機能 | 止めたログは検索できない |
| システムのログベース指標 | 保存されたログだけを数えるので、止めたログは数えられない |
| `_Default` バケットに定義したログベース指標 | バケットに入らないログは数えられない |
| プロジェクト単位のユーザー定義のログベース指標 | 除外したログも数え続ける。この指標に付けたアラートも動く |
| ログの一致を条件にしたアラート（ログベースのアラート） | 除外したログには動かない |

料金の前提（公式資料：[料金](https://cloud.google.com/stackdriver/pricing)）：ログバケットへの取り込みは $0.50/GiB（30 日分の保管を含む）、30 日を超える保持は $0.01/GiB・月です。
`_Required` バケット（Admin Activity の監査ログなど）は保持 400 日固定で料金がかからず、シンクの無効化も変更もできません。

**過去のログ**

切り替え前に `_Default` などに保存されたログの扱いを、次のどちらかに決めます。

- 期限まで Cloud Logging に残し、過去分はそちらで検索する。
  保持の料金は期限まで続く。
- Cloud Storage へコピーしてから ClickHouse に取り込む。
  コピーした LogEntry を L0 と同じ形で入れれば、MV1 の解析をそのまま使える。
  （PoC で確認）

**監査ログの正本**

Admin Activity の監査ログの正本は、Cloud Logging の `_Required` バケット（400 日）に残ります。
ClickHouse 側でノイズとして L1 から外した監査ログも、証跡としては失われません。
ClickHouse は、他のログと合わせて分析するための写しとして扱います。

### Pub/Sub と ClickPipes

**トピック**

- メッセージ保持は既定で有効にしません。
  保持を有効にすると、公開された全メッセージに保持期間分の保管料（$0.27/GiB・月）がかかります。
  （公式資料：[保管料](https://cloud.google.com/pubsub/pricing#storage_costs)）
- 再処理に使う元データは L0 に保存しています。
  トピックの保持が必要なのは、パイプの差し替えで過去の時刻へ遡るときだけです。
  その場合も、新しいパイプを境界時刻より前に作れば遡る必要はありません。
- 遡る作業をするときは、作業の前に短い保持（例：1 日）を有効にし、終わったら外します。
  保持を有効にする前のメッセージには遡れません。
- Pub/Sub の配信は at-least-once（少なくとも 1 回）なので、同じメッセージが二重に届くことがあります。
  重複は `MessageId` で見分けます。

**ClickPipe**

- 形式は JSONEachRow、宛先は既存の L0 です。
  `_raw_message`、`_message_id`、`_publish_time`、`_attributes` の仮想列だけを対応付けます。
- 開始位置は、作成時に latest、earliest、timestamp から選べます。
  （確認済み）
- 権限は「Only destination」で足ります。
  MV が `SQL SECURITY DEFINER` 付きであることが条件です。
  （確認済み）
- 管理サブスクリプションは `clickpipes-<パイプ ID>` という名前で、トピックと同じプロジェクトに自動で作られます。
  保持 7 日、ack 期限 60 秒、順序付けが有効です（[公式資料](https://clickhouse.com/docs/integrations/clickpipes/pubsub/overview)）。
  有効期限は 31 日に設定されていて、使われないまま 31 日たつと失効します（設定値を確認、失効そのものは未確認。[Pub/Sub の既定の有効期限](https://cloud.google.com/pubsub/docs/subscription-properties)）。
  パイプを削除すると消え、停止しただけでは残ります。
  （確認済み）
- 管理サブスクリプションの未処理のメッセージは、公開から 1 日以内なら保管料がかかりません。
  取り込みが 1 日を超えて止まると、滞留に保管料がかかり始めます。
  （公式資料：[保管料](https://cloud.google.com/pubsub/pricing#storage_costs)）
- パイプは約 5 秒ごとに INSERT します。
  公開から格納までは中央値 3 秒前後、p99 で約 5 秒でした。
  （確認済み）
- レプリカの大きさと数は、[計画](02-planning.md) の「大きさの見積もり方」で流量から決めます。
  既定は最小の大きさ（XS）が 1 つです。
  （公式資料、量に応じた値は PoC で確認）

**Cloud Storage を経由する経路（任意）**

- 量が多く、数秒で届く必要のないログは、Cloud Storage へのシンクとオブジェクトストレージの ClickPipe で取り込めます。
  そのログには Pub/Sub の公開と配信の料金がかからず、代わりに Cloud Storage の保存と操作の料金（[料金](https://cloud.google.com/storage/pricing)）と、パイプを 1 本増やす分のコンピュートの料金がかかります。
  オブジェクトストレージの ClickPipe には、取り込んだ量に応じた料金がかかりません（[ClickPipes の料金](https://clickhouse.com/docs/products/cloud/reference/billing/clickpipes/clickpipes-for-streaming-and-object-storage)）。
  （公式資料）
- Cloud Logging は Cloud Storage へ 1 時間ごとにファイルを書くので、ログが届くまでに時間がかかります。
  検証では、ログの時刻の約 10 分後から 1 時間 10 分後でした。
  （確認済み）
- Cloud Storage から読んだ行は、専用のテーブルと MV を通って L0 に入り、L0 から先は Pub/Sub から届いた行と同じように流れます。
  導入のときからこの経路を使う場合は、Terraform の `gcs_route_filter` で作れます（[導入](04-setup.md) の手順 5）。
  Pub/Sub 経由で届いているログを後から移す手順は、[運用](07-operations.md) の「一部のログを Cloud Storage 経由に移す、Pub/Sub 経由に戻す」にあります。
  （確認済み）

**認証とネットワーク**

- ClickPipes の認証は、サービスアカウントの鍵ファイルか、Workload Identity（Beta、[GCP Workload Identity](https://clickhouse.com/docs/integrations/clickpipes/security/gcp-workload-identity)）です。
  Workload Identity では、ClickPipes がサービスごとに管理する Google のサービスアカウントに権限を付け、鍵を作りません（`clickpipes_auth`）。（確認済み）
  どちらの場合も、公式の最小権限ロール（[Pub/Sub IAM permissions](https://clickhouse.com/docs/integrations/clickpipes/pubsub/auth)）をプロジェクト単位で付けます（`terraform/gcp.tf`）。
  鍵を使う場合は、鍵の保管とローテーションの担当を決めます。
- このロールは、プロジェクト内のトピックの一覧と、サブスクリプションの作成、受信、削除を許します。
  ClickPipes は管理サブスクリプションのほかに、確認用の一時的なサブスクリプション（`clickpipes-discovery-<uuid>`）も作るためです。
  範囲を狭めたい場合は、ログの送出専用のプロジェクトにトピックを置きます。
- Pub/Sub が VPC Service Controls の境界の中にある場合、境界の外にある ClickPipes から読めるかを確かめます。
  （PoC で確認）
- ClickHouse Cloud のサービスは、トピックのメッセージが保存されるリージョンと同じリージョンに置きます。
  リージョンをまたぐと、配信に転送料がかかります。
  （公式資料：[料金](https://cloud.google.com/pubsub/pricing)）

### テーブル定義

列と設定の正本は `sql/` の DDL です。

**L0 `gcl_landing_v1`**（`sql/10_landing_v1.sql`）

| 列 | 型 | 内容 |
|---|---|---|
| `_message_id` | String | Pub/Sub のメッセージ ID |
| `_publish_time` | DateTime64(3) | Pub/Sub の公開時刻。境界時刻 T の基準 |
| `_attributes` | Map(String, String) | メッセージの属性 |
| `_raw_message` | String | LogEntry の JSON そのまま |

MergeTree、公開日でパーティション、`ORDER BY _publish_time`、保持 7 日（`landing_ttl_days`）。

**L1 `gcl_logs_v1`**（`sql/20_logs_v1.sql`、解析は `sql/30_logs_v1_mv.sql`）

| 役割 | 列 |
|---|---|
| 時刻 | `Timestamp`、`ReceiveTimestamp`、`PublishTime`、`InsertedAt` |
| 重大度 | `SeverityText`、`SeverityNumber` |
| 発生元 | `ServiceName`、`ResourceType`、`ProjectId`、`LogName`、`LogId` |
| 本文 | `Body`、`PayloadType`、`ProtoPayload` |
| トレース | `TraceId`、`SpanId`、`TraceSampled`（`SpanId` はログが書いたまま。検証環境の Cloud Run のリクエストログでは、14 件中 1 件が 16 桁の 16 進数でなく 10 進数だった） |
| HTTP | `HttpMethod`、`HttpStatus`、`HttpUrl`、`HttpLatencySeconds`、`HttpUserAgent`、`HttpRemoteIp` |
| ソースと操作 | `SourceFile`、`SourceLine`、`SourceFunction`、`OperationId`、`OperationProducer` |
| 識別子と解析の状態 | `InsertId`、`MessageId`、`ParseOk`、`ParserVersion` |
| 属性 | `ResourceAttributes`、`LogAttributes`（Map）、`ResourceAttributeItems`、`LogAttributeItems`（`key=value` の ALIAS 列） |

| 設定 | 値 |
|---|---|
| エンジンとパーティション | MergeTree、`Timestamp` の日付 |
| 並び順 | `(toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)`（ClickStack の既定と同じ） |
| テキストインデックス | `lower(Body)` は `ngrams(2)`、`TraceId` と属性のキー・`key=value` は `array` |
| 保持 | 400 日（`logs_ttl_days`） |
| Map の保存形式 | マージ後の部分だけ `with_buckets` |

**集計テーブル**

| テーブル | 元 | 列 | エンジン |
|---|---|---|---|
| `gcl_logs_1m_v1`（L3、`sql/40_rollup_1m_v1.sql`） | L1 | `Minute`、`ProjectId`、`ServiceName`、`SeverityText`、`HttpStatus`、`Cnt` | AggregatingMergeTree |
| `gcl_noise_1m_v1`（ノイズの件数、`sql/50_noise_rollup_v1.sql`） | L0 | `Minute`、`ProjectId`、`Rule`、`ServiceName`、`Principal`、`Cnt` | AggregatingMergeTree |

L2 の例は `sql/examples/` にあります（`audit_events_v1` は操作者の順、`gke_upgrade_events_v1` は GKE のアップグレード通知）。

### L0：着地テーブル

- 列は `_message_id`、`_publish_time`、`_attributes`、`_raw_message` だけです。
  MergeTree で、公開日でパーティションを分け、保持期限（TTL）を公開から 7 日にします。
- 保持日数は、取り込みの遅延、切り替えとバックフィル、照合とロールバックに必要な日数に余裕を加えて決めます。
- L0 には再配信の重複が別の行として残ります。
  L0 から作り直すときは、`LIMIT 1 BY` でメッセージ ID ごとに 1 行にします。
  ランブック 10 で入れた行はメッセージ ID が空なので、その行は LogEntry の識別子（logName、insertId、timestamp）で分けます。
  式の全文はランブック 02、03、08 にあります。
- Null エンジンにもできますが、そうすると L0 を使う仕組みがすべて使えなくなります。
  処理が停滞したバッチの監視、解析を直した後の作り直し、L2 のバックフィル、ノイズの除外条件の取り消しです。
  既定は MergeTree とします。

### L1：解析と検索用テーブル

LogEntry の共通項目は `JSONExtract(_raw_message, 'Tuple(...)')` でまとめて解析し、名前付き Tuple から各列を取り出します。
このほか、1 行ごとに `isValidJSON`（`ParseOk` 列）と `JSONExtractKeys`（列にない項目を見つける）でも本文を読みます。
項目ごとに JSONExtract を呼ぶ方式と比べ、CPU は約 1/2.7 でした。
（確認済み）

**時刻**

- `Timestamp` は、LogEntry の `timestamp` が `_publish_time` の 30 日前から 1 日後までにあるとき、その値です。
  範囲の外の行と `timestamp` のない行は `_publish_time` にし、元の値は文字列のまま `entry.timestamp` 属性に残します。
- ログバケットが保存するのは、24 時間先までの未来の時刻と、バケットの保持期間内の過去の時刻です（[ルーティングの概要](https://cloud.google.com/logging/docs/routing/overview)）。
  それより古い時刻のエントリーも、シンクへは送られます（[Cloud Logging の上限](https://cloud.google.com/logging/quotas)）。
  上の範囲は、保持期間が既定の 30 日のバケットと同じ範囲です。
  1 回の INSERT が書く日付パーティションの数を抑え、遠い未来の日付を L1 に入れないために設けています。
- `Timestamp` は到着順に並びません。
  遅れて届いたログは過去の日付のパーティションに入ります。
- `ReceiveTimestamp`（Cloud Logging の受信時刻）と `PublishTime`（Pub/Sub の公開時刻）も持ちます。

**ServiceName**

| ログの種類 | ServiceName |
|---|---|
| 監査ログ（protoPayload が AuditLog） | API のサービス名（例 `compute.googleapis.com`） |
| GKE のコンテナログ | 名前空間/コンテナ名 |
| Cloud Run、Cloud Functions、App Engine | サービス名、関数名、モジュール名 |
| Cloud Run のジョブ | `job/`ジョブ名 |
| GCE インスタンス | インスタンス名（ラベルがなければインスタンス ID） |
| GKE のコントロールプレーン | `control-plane/`コンポーネント名 |
| 上記以外（各行のラベルがない場合も含む） | リソースの種類/ログ ID（例 `k8s_node/kubelet`）。リソースの種類がなければログ ID、ログ ID がなければリソースの種類、どちらもなければ `unknown` |

GCE のログには、インスタンス名のラベル（`compute.googleapis.com/resource_name`）を持たないものがあり（検証環境では `shielded_vm_integrity`、6 時間で 1,663 件中 4 件）、同じ VM が名前とインスタンス ID の 2 つの `ServiceName` に分かれます。

**本文（Body）**

次の順で最初に見つかったものを入れます。

1. `textPayload`
2. jsonPayload の `message`、なければ `msg`
3. 監査ログ（protoPayload が AuditLog）は「サービス名 メソッド名」
4. httpRequest があれば「メソッド ステータス URL」（ロードバランサのログなど）
5. jsonPayload の JSON 全体
6. 監査ログ以外の protoPayload は「[型名] 先頭部分」
7. どれもなければ「[ログ ID]」

本文と ServiceName は、検証した種類のログ（監査ログ、GKE、Compute Engine、App Engine、ロードバランサ風、ペイロードなしなど）では空になりませんでした。
（確認済み）

**属性の名前の付け方**

| 格納先とキー | 内容 |
|---|---|
| ResourceAttributes の各キー | LogEntry の resource.labels（project_id、cluster_name、namespace_name など）と resource.type |
| LogAttributes の `labels.*` | LogEntry の labels |
| LogAttributes の接頭辞なしのキー | jsonPayload の最上位のキー。入れ子の値は JSON 文字列のまま |
| LogAttributes の `audit.*` | 監査ログの methodName、resourceName、principalEmail、callerIp、userAgent、statusCode（protoPayload が AuditLog のときだけ） |
| LogAttributes の `kv.*` | 本文の `key="value"`（klog、logfmt）を分解したもの。`kv.latency_ms` は latency をミリ秒に直した値。本文の `=` が 1,000 個を超えるログ（HTML のページなど）は分解しない（`extractKeyValuePairs` は 1,000 組を超えると例外を出し、MV のバッチが止まるため） |
| LogAttributes の `entry.*` | 列にしていない LogEntry の項目（split、errorGroups、apphub、otel、metadata など。将来足される項目も含む）。項目名を列挙せずに残りを入れる |
| LogAttributes の `http.*`、`operation.*` | 列にしていない httpRequest（responseSize、referer、protocol、cacheHit など）と operation（first、last）の項目 |
| LogAttributes の `proto.type` | protoPayload の型（`@type`） |

- `key="value"` の分解は、本文に `="` を含むすべての行に適用されます。
  意図しないキーが増える可能性があるので、対象を特定の ServiceName に絞ることを検討します。
- 属性は Map 型にします。
  ClickStack の公式の推奨で、JSON 型は ClickStack ではベータであり、キーが少なく安定している場合向けとされています。
  （公式資料：[Map と JSON](https://clickhouse.com/docs/clickstack/ingesting-data/schema/map-vs-json)）
- jsonPayload に新しいキーを追加し続けるアプリでは、LogAttributes のキーが増え続けます。
  Map の保存形式は、マージ後のパートだけ `with_buckets`（キーごとに分けて保存）にします。
  1 行あたりのキーの平均が 32 個未満のパートは分割されず、従来の形式と同じになります。
  キーが増えたパートだけが、マージ時に自動で分割されます。
  （確認済み）
- 強制的に分割すると、1 つのキーを読むクエリは速くなりますが、Map 全体を読むクエリと INSERT は遅くなり、保存量も増えます。
  平均 2〜12 個のキーのログでは、1 つのキーを読むクエリが 2〜3 割速く、Map 全体を読むクエリが 2.4 倍遅くなりました。
  平均が 32 個を超えるまでは強制しません。
  （確認済み）
- よく絞り込むキーは、独立した列として保存することもできます。

**重大度と解析の状態**

- LogEntry の severity をそのまま `SeverityText` に入れ（空なら DEFAULT）、`SeverityNumber` は OpenTelemetry（OTel）の値に対応させます。
- `ParseOk`（JSON として読めたか）と `ParserVersion`（解析の版）を必ず入れます。

**値がないときの扱い（Nullable を使わない）**

どの列も Nullable にしていません。
値がないときは、型ごとの既定値が設定されます。
ClickHouse は、NULL を識別する情報を別に持つため処理が遅くなるとして、Nullable を避けるよう勧めています。
ClickStack の既定スキーマも Nullable を使っていません。
（公式資料：[Nullable を避ける](https://clickhouse.com/docs/best-practices/select-data-types#avoid-nullable-columns)）

| LogEntry の値 | String の列 | 数値の列 | Bool の列 | 属性（Map） |
|---|---|---|---|---|
| 項目がない | `''` | `0` | `false` | キーなし |
| `null` | `''` | `0` | `false` | キーあり、値 `''` |
| 型が違う（数値が文字列 `"200"` など） | 文字列に変換される | 数値に変換される | `"true"` は `false` | 文字列に変換される |
| 時刻がない、読めない | 1970 年 | ― | ― | ― |

- 列では「値がない」と「0、空、false」を区別できません。
  例えば HTTP の値を集計するときは、`HttpMethod != ''` などで HTTP のログに絞ります。
- `Timestamp` は、読めないときと範囲の外のときに公開時刻で補うので、1970 年や遠い未来の日付にはなりません。
- 属性では `mapContains(LogAttributes, 'キー')` で、そのキーがあるかを見分けられます。
  監査ログ、`entry.*`、`http.*` の属性は、空の値を入れません。
- 属性の値を数値として使うときは、検索時に `toFloat64OrNull(LogAttributes['キー'])` のように変換すると、変換できない値を NULL として扱えます。

**ノイズの対処**

どのログがノイズになるかは環境で変わります。
並走中に、ClickStack のパターン抽出や件数の上位から見つけ、性質に応じて次のどちらかで対処します。

| 対処 | 向くノイズ | 注意 |
|---|---|---|
| MV で除外し、件数だけをノイズ用の集計テーブルに残す | 除外条件を後から変更する可能性があるもの。`_Default` への保存を止めた後、ClickHouse にしか残らないもの | L0 の保持期間内なら作り直して戻せる。Pub/Sub と ClickPipes の転送量は減らない |
| Pub/Sub へのシンクのフィルタで除外する（Terraform の `sink_exclusions`） | Cloud Logging 側にも残り（`_Required` 行きなど）、量が多く、ClickHouse で検索しないもの | Pub/Sub の料金も減る。件数は ClickHouse から見えなくなる |

例：GKE では、コントローラーのリーダー選出とノードの生存通知のために、Kubernetes の Lease の更新（`io.k8s.coordination.v1.leases.update`）が数秒ごとに監査ログとして出ます。
検証環境では件数の上位を占めたので、MV で L1 から外し、件数だけを残しました。
（確認済み）
同じ条件を MV1 とノイズの集計 MV の両方に書くので、片方だけを修正すると、除外件数と集計件数が一致しなくなります。
L2 も L0 から読むので、同じ条件を書きます（`sql/examples/l2_audit_events_v1.sql`）。

**検索用テーブルと全文検索**

- 列名は ClickStack の OTel ログ形式に合わせます（Timestamp、ServiceName、SeverityText、Body、LogAttributes、ResourceAttributes など）。
- 日付でパーティションを分け、並び順は `(toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)` にします。
  ClickStack の既定と同じです。
- ログの種類ごとに保持期間を変えたい場合（監査ログは長く、アプリのログは短く）は、テーブルを分けるか、行ごとの TTL を使います。
- 1 回の INSERT の 1 ブロックがまたげるパーティションは、既定で 100 までです。
  超えると INSERT が失敗します（[max_partitions_per_insert_block](https://clickhouse.com/docs/reference/settings/session-settings/max-partitions)）。
  MV1 は `Timestamp` を公開時刻の 30 日前から 1 日後までに収めるので、パイプの 1 回のバッチはこの上限に届きません（[トラブルシューティング](08-troubleshooting.md) の「1 回の INSERT がまたぐパーティションが多すぎる」）。

**パーティションの切り方**

L1 のパーティションの粒度は、保持期間と 1 日あたりのログの量で決めます。
本書の L1 は日ごと（`toDate(Timestamp)`）です。
パーティションはデータを管理する単位で、クエリを速くするための仕組みではありません（公式資料：[パーティションキーの選び方](https://clickhouse.com/docs/best-practices/choosing-a-partitioning-key)）。
粒度を変えると、次の点が変わります。

- マージは 1 つのパーティションの中だけで行われます。
  パーティションを細かくすると、マージが進んでも残るパートの数が増えます。
- `ttl_only_drop_parts = 1` では、期限切れの行は、すべての行が期限を過ぎたパートごとに消えます（公式資料：[ClickStack の TTL](https://clickhouse.com/docs/use-cases/observability/clickstack/ttl)）。
  パーティションを粗くすると、期限を過ぎた行が長く残ります。
- 過去の日の作り直し（`REPLACE PARTITION`）と、過去の行への反映（`IN PARTITION` を付けたミューテーション）は、パーティションが単位です。

| | 日ごと | 週ごと | 月ごと |
|---|---|---|---|
| `PARTITION BY` | `toDate(Timestamp)` | `toMonday(Timestamp)` | `toYYYYMM(Timestamp)` |
| 400 日保持でのパーティションの数 | 約 400 | 約 58 | 約 14 |
| 期限を過ぎた行が残る期間 | 最大で約 1 日 | 最大で約 1 週間 | 最大で約 1 か月 |
| 作り直しと `IN PARTITION` の単位 | 1 日分 | 1 週間分 | 1 か月分 |

期限を過ぎた行が残る期間は、1 つのパートがパーティションの全期間の行を持つ場合の値です。

同じ行を 3 通りのパーティションで持つテーブルを作り、比べました（ClickHouse Cloud 26.8.1）。
1 日 約 125,000 行（約 5 MiB）を 400 日分入れた小さなテーブルです。
条件と数値は [検証記録](09-findings.md) の「パーティションの粒度」にあります。
（確認済み）

- 投入の約 30 分後のアクティブなパートは、日ごとが 503 個、週ごとが 155 個、月ごとが 55 個でした。
  パートの数は、マージが進んでもパーティションの数（370、53、13）より減りません。
- 期間を絞った集計、全文検索、時刻の条件を付けない ID での検索は、読んだ行数も時間もほぼ同じでした。
- 並び順で最新の 200 件を取るクエリ（ClickStack の検索画面が出す形）は、選ばれたパートの数に応じて読む量が増えました。
  365 日の範囲では、日ごとが約 0.61 秒（1,608 万行）、週ごとが約 0.24 秒（566 万行）、月ごとが約 0.06 秒（137 万行）です。
  1 日の範囲では差がありません。
- 投入の直後に残っていた期限切れの行は、日ごとが期限の当日の約 7 万行、月ごとが 11 日にまたがる約 117 万行でした。
- 最新のパーティションへの `MATERIALIZE INDEX` が書き直したのは、日ごとが 1 パート（125,000 行）、月ごとが 6 パート（387.5 万行）でした。

公式の目安は、保持が日や週の単位なら日ごと、月や年の単位なら月ごとです（公式資料：[TTL でデータを管理する](https://clickhouse.com/docs/guides/developer/ttl)）。
400 日の保持はこの目安では月ごとの側ですが、本書は次の理由で日ごとにしています。

- 日ごとのパーティションは 400 日で約 400 個で、公式の目安（パーティションキーの値は 100〜1,000 種類より少なく）に収まります（公式資料：[パーティションキーの選び方](https://clickhouse.com/docs/best-practices/choosing-a-partitioning-key)）。
- 検証環境の本線の L1 では、1 日 約 250 MiB の日のパーティションは、8〜30 日前で 2〜6 パート（平均 3.7）、31〜68 日前で 2〜5 パート（平均 3.2）でした。
  （確認済み）
  この割合なら 400 日で約 1,300〜1,500 パートで、`max_parts_in_total`（10,000）に届きません（見積もり）。
  69 日より前のパーティションは、この量では観測していません。
- [運用](07-operations.md) の付録 A2 は、L0（保持 7 日）から 1 日分を作り直して `REPLACE PARTITION` で差し替えます。
  週ごとや月ごとにすると、差し替えるパーティションの全期間が L0 に残っている必要があり、L0 の保持をパーティションの期間より長くすることになります。
- 過去の行への反映を 1 日分ずつ流せます（[運用中のチューニング](11-advanced-tuning.md) の「7. 過去の行への反映はパーティションごとに流す」）。
- 期限を過ぎた行が約 1 日で消えます。

次の場合は、粒度を変えることを検討します。

| 状況 | 切り方 | 理由 |
|---|---|---|
| 保持が 3 年以上で、日ごとのパーティションが 1,000 個を超える | 週ごと、または月ごと | 公式の目安を超える（3 年で 1,095 個） |
| 1 日の量が小さく、長い期間を検索することが多い | 週ごと、または月ごと | マージはパーティションをまたがないので、日ごとでは小さなパートが日数分残る（検証では平均 3.5 MiB）。最新の N 件を取るクエリは、選ばれるパートが多いほど読む量が増える |
| 1 日の量が大きい（数十 GiB 以上） | 日ごとのまま | 作り直しとミューテーションの単位が大きくなる（1 日 30 GiB なら月ごとで約 900 GiB）。マージでできるパートの大きさには上限がある（既定で 150 GiB、公式資料：[max_bytes_to_merge_at_max_space_in_pool](https://clickhouse.com/docs/reference/settings/merge-tree-settings/max-bytes#max_bytes_to_merge_at_max_space_in_pool)）ので、パーティションを粗くしてもパートの数はパーティションの大きさ ÷ 150 GiB より減らない。この量での週ごとと月ごとは検証していない |
| 期限を過ぎた行を残せない | 日ごとのまま | 粗くする場合は、TTL をパーティションの期間の分だけ短くする |

PoC の前は、1 日のディスク上の量を仮に置いて、粒度を見積もります。

1. 1 日のディスク上の量を出します。
   [費用の見積もり](03-cost.md) の「PoC の前に概算する」の 3 と同じく、1 日の量を仮の圧縮率で割った値です。
2. 150 GiB を 1 日のディスク上の量で割ります。
   1 つのパーティションが、マージでできるパートの大きさの上限（既定で 150 GiB）に達する日数です。
   パーティションの期間をこの日数より長くしても、パートの数は減りません。
3. パートの数を見積もります。
   1 パーティションのパートの下限は、パーティションの大きさ ÷ 150 GiB（切り上げ）です。
   実際には下限より多く残ります（検証環境の本線の L1 では、1 日 約 250 MiB のパーティションに 2〜6 個）。
   量が大きい場合にどれだけ多く残るかは検証していないので、下限の数倍を見込みます。
   これに保持期間中のパーティションの数を掛けた値が、`max_parts_in_total`（10,000）より十分に小さいことを確かめます。

| 1 日のディスク上の量 | パーティションが 150 GiB に達する日数 | 読み方 |
|---|---|---|
| 1.5 GiB | 約 100 日 | 月ごとにしても、1 パーティションは上限より小さい |
| 15 GiB | 約 10 日 | 週ごとは上限より小さく、月ごとは上限を超える |
| 150 GiB | 1 日 | 日ごとで上限に達する。粗くしてもパートは減らない |

（見積もり）

この日数は、粗くしてもパートが減らなくなる境目です。
粗くすることを勧める値ではありません。
作り直しとミューテーションの単位と、L0 の保持は、上の表のとおり別に判断します。

圧縮率はログの内容で変わるので、見積もりが 2 倍ずれれば、この日数も 2 倍ずれます。
境目に近いときは、日ごとを選びます。
保持が 1,000 日より短ければ、量がどちらに外れても、日ごとのパーティションで困りにくいためです。
量が見積もりより大きかった場合、粗いパーティションでは作り直しの単位だけが大きくなります。
量が見積もりより小さかった場合、日ごとのパートは「日数 × 数個」にとどまります（上の見積もりでは、400 日で約 1,300〜1,500 個）。
PoC で本番の量を流したら、1 日のディスク上の量とパートの数（`verify/checks.sql` の 15 番）を測ります。
粒度を変えるなら、本番の前にテーブルを切り替えます。

- 日より細かくはしません。
  時間ごとにすると、400 日で 9,600 個のパーティションになり、1 パーティションに 1 パートでも `max_parts_in_total`（10,000）に近づきます。
- 集計テーブルは小さいので、月ごとが合います（[計画](02-planning.md) の「集計テーブルのパーティション」の行）。
- `PARTITION BY` は後から変えられません。
  変えるときは新しいテーブルに切り替えます（[運用](07-operations.md) の付録 A3）。
  `verify/checks.sql` の 15 番と、付録 A2 の SQL ひな型（`sql/runbooks/02_rebuild_partition.sql`）は日ごとのパーティションを前提にしているので、合わせて書き換えます。

**日本語の検索**

ClickStack は、検索窓に入れた語を `hasAllTokens(lower(Body), lower('語'))` に変換し、`lower(Body)` のテキストインデックスを使います。
検索の経路によっては `hasToken` を出すこともあります。
2 文字ずつのインデックスは、ClickHouse Cloud 26.6 ではどちらの形でも使われましたが、clickhouse local 26.7 では `hasAllTokens` でしか使われませんでした。
（確認済み）
使う版で EXPLAIN を確かめます（`verify/checks.sql` の 7 番）。

インデックスの区切り方を単語単位（`splitByNonAlpha`）にすると、日本語の文はまるごと 1 つの語になります。
そのため日本語の語で検索すると、エラーにならずに 0 件になります。
2 文字ずつの区切り（`ngrams(2)`）なら検索できます。

合成ログ約 110 万行での例です。
（確認済み）

| lower(Body) の区切り方 | 「タイムアウト」の件数 | 「timeout」の件数 | インデックスのサイズ |
|---|---|---|---|
| 単語単位（splitByNonAlpha） | 0 件 | 70,311 件 | 3.3 MiB |
| 2 文字ずつ（ngrams(2)） | 92,517 件 | 70,311 件 | 15.1 MiB |
| 参考：LIKE で数えた件数 | 92,517 件 | 70,311 件 | ― |

- 日本語のログがある環境では、`lower(Body)` のインデックスを `ngrams(2)` にします。
  合成ログでは、英語の語も単語単位の区切りと同じ件数でした。
  インデックスの容量は、単語単位の区切りの約 4.5 倍になります。
- 1 つの式に付けられるテキストインデックスは 1 つまでなので、両方の区切り方を同時には使えません。
- 1 文字だけの語は検索できません。
  1 文字で探すときは SQL の LIKE を使います。
- 2 文字ずつの断片がすべて含まれていれば一致とみなすので、別の並びの文字列にも一致します。
  例えば「ムアウトタイム」を含む本文も「タイムアウト」に一致します。
  件数を厳密に数えるときは、LIKE で確かめます。
  （確認済み）
- 英語の語と数字でも同じことが起こります。
  `error` は "narrow corner of the room" を含む本文に、`404` は "request took 140ms at 2026-04-04" を含む本文に一致します。
  短い語や数字の ID では、単語単位の区切りより多くの行が返ることがあります。
  （確認済み、clickhouse local 26.7）
- インデックスを使わずに実行すると（`use_skip_indexes = 0` を指定した場合など）、日本語の語は一致せず 0 件になりました（clickhouse local 26.7）。
  （確認済み）
- 属性のインデックスは、ClickStack の既定スキーマと同じく、キーの一覧（`mapKeys`）と「キー=値」の組（`LogAttributeItems` などの ALIAS 列）に付けます。
  この列があると、ClickStack は属性の絞り込みを `has(LogAttributeItems, 'キー=値')` に変換し、このインデックスが使われます。
  （確認済み）

### L3：集計テーブル

- 分単位の件数（プロジェクト、ServiceName、重大度、HTTP ステータス別）を L1 から MV で作ります。
  L1 にパーティション操作（REPLACE/MOVE PARTITION）をしたときは自動で更新されないので、同じ日を作り直します。
- ノイズの除外条件で除いたログの分単位の件数（プロジェクト、規則名、サービス名、操作者別）を、L0 から直接作ります。

### L2：型付きテーブル

L2 は任意です。
例は `sql/examples/` にあります。

- `sql/examples/l2_audit_events_v1.sql`：監査ログを操作者の順に並べた表。
  「操作者で頻繁に絞るのに、L1 の並び順では読み取り量が減らない」という判断基準に対応します。
  ハンズオンで使います。
- `sql/examples/l2_gke_upgrades_v1.sql`：GKE のアップグレード通知を、ノードプール、状態、版、開始・終了時刻の列にした表。

### 重複の扱い

- 重複には、Pub/Sub の再配信（同じ `MessageId`）と、同じログの二重送出（同じ `LogName`、`InsertId`、`Timestamp`）があります。
- L1 には重複を残し、件数を正確に数えたい集計だけ、クエリで `MessageId` ごとに 1 件にします。
  ClickStack の件数グラフは重複を含んだまま数えます。
- 平常時の重複はごく少なく、パイプの一時停止や障害の後に増えます。
  `verify/checks.sql` の 3 番で確かめます。

### 個人情報、権限、本番の構成、監視

**個人情報と権限**

- L1 には個人を特定できる値が入ります。
  監査ログの `audit.principalEmail`（操作者のメールアドレス）と `audit.callerIp`（呼び出し元 IP）、アプリが本文や jsonPayload に出した値です。
- 誰が何を見られるかを、チームや用途ごとに決めます。
  ClickHouse の行ポリシーで、`ProjectId` や名前空間ごとに見える行を分けられます。
- 列の値を伏せたい場合は、取り込み時に MV で除外するかハッシュ化します。
- 検索の負荷を抑えるため、ClickStack の利用者に検索のタイムアウトやクォータを設定します。
- 保持期間（TTL）は、個人情報の扱いの規程と合わせて決めます。

**本番の構成**

- サービスは 2 レプリカ以上にし、アイドル時の自動停止を無効にします（取り込みは常時続くため）。
- ClickPipes のレプリカ数とサイズは、取り込み量と遅延を測って決めます。
- 取り込みと ClickStack の検索のコンピュートを分けて、互いに干渉しないようにする構成も取れます。
  大きなバックフィルも、検索とは別のコンピュートで実行します。
  （PoC で確認）
- バックアップは、長期間のログでは保管料と同等以上の費用になりうるので、頻度と世代を要件から決めます。
  L0 と Cloud Logging の `_Required` で再現できる範囲は、バックアップの対象から外せるか検討します。

**監視**

| 見るもの | 方法 | わかること |
|---|---|---|
| シンクの送出件数と取り込み件数の差 | Cloud Monitoring の `logging.googleapis.com/exports/log_entry_count`（シンク別）と、L0 の公開時刻ごとの件数を 1 時間ごとに比べる | 経路のどこかでの欠損。検証では 1 時間ごとの差が 0.1% 未満だった（時間の境目のずれ） |
| L0 にあって L1 にない行 | `verify/checks.sql` の 2 番 | MV のエラーで処理が停滞したバッチ |
| 失敗した INSERT | `system.query_log`（`verify/checks.sql` の 6 番） | MV のエラー、権限、パーティション数の上限など |
| 取り込みの遅れ | `_publish_time` から格納までの p99（`verify/checks.sql` の 1 番） | パイプの処理能力の不足 |
| シンクの送出エラー | Cloud Monitoring の `logging.googleapis.com/exports/error_count` | シンクの権限やトピックの問題 |

検証では、MV のエラーを放置すると約 60 分でパイプが止まりました。
このため、L0 と L1 の差と失敗した INSERT には通知を付けます。
