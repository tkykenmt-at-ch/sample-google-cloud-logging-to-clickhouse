# 導入

[English](../en/04-setup.md) | 日本語

Terraform で、Google Cloud 側のリソース、ClickHouse のテーブルと MV、ClickPipe、ClickStack のソースとダッシュボードを作ります。
Terraform を使う場合は、このページの「手順」の節だけを実行します。
Terraform を使えない場合は、同じ構成を画面だけで作る [ブラウザで導入する](05-setup-console.md) を使います（どちらか一方だけを実行します）。
gcloud と clickhousectl で 1 つずつ作りながら仕組みを確かめる手順は、[ハンズオン](06-hands-on.md) の第 3 部にあります。
設計の理由は [設計](01-design.md) にあります。

## 始める前に

- **まず検証用のプロジェクトで試します。**
  `terraform apply` を実行した時点から、シンクはプロジェクトの全ログをトピックへ送ります。
- **Pub/Sub の料金がかかります。**
  検証環境では、Pub/Sub に送った量が Cloud Logging の課金対象の約 5 倍になりました（[検証記録](09-findings.md) の「Pub/Sub の課金対象量」）。
  差の大半は、Cloud Logging が課金しない `_Required` 行きの監査ログでした（課金対象のログだけなら約 1.2 倍）。
  量の多いノイズは、`sink_exclusions` でシンクから除外できます。
- **サービスアカウントの鍵は Terraform の state に保存されます。**
  state は、暗号化したリモートのバックエンドに、アクセスを絞って置きます（`terraform/terraform.tf` に例があります）。
  サービスが Workload Identity（Beta）に対応していれば、`clickpipes_auth = "workload_identity"` で鍵を使わずに読ませられます（[運用](07-operations.md) の「鍵から Workload Identity へ切り替える」）。
- **ClickPipes の権限はプロジェクト全体に及びます。**
  公式の最小権限ロール（[Pub/Sub IAM permissions](https://clickhouse.com/docs/integrations/clickpipes/pubsub/auth)）は、プロジェクト内のサブスクリプションの作成、受信、削除を許します。
  範囲が広すぎる場合は、ログの送出専用のプロジェクトにトピックを置きます。
- **既存の `_Default` バケットへの保存は変わりません。**
  保存を止める作業は導入に含めず、[運用](07-operations.md) の「本番ログへ切り替える」で扱います。

## 作成するリソース

| 場所 | リソース | 役割 | 定義 |
|---|---|---|---|
| Google Cloud | Pub/Sub トピック | シンクの送信先。メッセージ保持は設定しない | `terraform/gcp.tf` |
| Google Cloud | Log Router のシンク | プロジェクトの全ログ（既定）をトピックへ送る | `terraform/gcp.tf` |
| Google Cloud | トピックの IAM | シンクの書き込み用 ID にメッセージの公開権限を付与する | `terraform/gcp.tf` |
| Google Cloud | カスタムロール、サービスアカウント、鍵 | ClickPipes がトピックを読み、管理サブスクリプションを作る | `terraform/gcp.tf` |
| ClickHouse Cloud | データベース `gcl` のテーブルと MV | L0、L1、MV1、L3（分単位の件数）、ノイズの件数 | `sql/10`〜`sql/50` |
| ClickHouse Cloud | ClickPipe | トピックを L0 に取り込む | `terraform/clickhouse.tf` |
| ClickStack | ログソースとダッシュボード | L1 を検索・可視化する（任意） | `terraform/clickstack.tf` |

テーブルと MV は、Terraform から `tools/chq.py` を呼び出し、`sql/` のファイルを実行して作成します。
ClickHouse の Terraform プロバイダには DDL を実行するリソースがないためです。
どの文も `CREATE ... IF NOT EXISTS` なので、再実行しても既存のテーブルは変わりません。
そのため、作成後に TTL などの値を変えても、既存のテーブルには反映されません（「作成後に設定を変える」を参照）。

一部のログを Cloud Storage 経由で取り込む経路も、同じ Terraform で作れます。
追加で作るリソースは、手順 5 にあります。

## 前提

- ClickHouse Cloud のサービス（26.6 以降）。
  トピックのメッセージの保存先は、`topic_storage_regions` でこのサービスと同じリージョンに限定します（手順 2）。
- ClickHouse Cloud の API キー（書き込みができる権限）と組織 ID。
- Google Cloud のプロジェクトで、トピック、シンク、サービスアカウント、カスタムロール、IAM を作れる権限。
- プロジェクトで Pub/Sub、Cloud Logging、IAM の API が有効になっていること（手順 1）。
- ローカル環境に Terraform 1.9 以降、`gcloud`、`python3`、`clickhousectl`。
- `tools/chq.py` を初めて実行すると、`clickhousectl` がそのサービスに Query API のエンドポイントとキーを作ります（`Provisioning Query API endpoint + key` と表示されます）。
- サービスアカウントの鍵の作成を組織のポリシー（`iam.disableServiceAccountKeyCreation`）で禁止している場合は、許可された手順で作った鍵ファイルを用意します（`service_account_key_file`）。

## 手順

### 1. 認証

```bash
# Terraform の google プロバイダが使う認証情報（Application Default Credentials）
gcloud auth application-default login

# 使う API を有効にする（有効になっていれば何もしない）
gcloud services enable pubsub.googleapis.com logging.googleapis.com iam.googleapis.com --project <project>

# Terraform の ClickHouse プロバイダは 3 つとも読み、clickhousectl（tools/chq.py が呼ぶ）は API キーの 2 つを読む
export CLICKHOUSE_ORG_ID=<organization id>
export CLICKHOUSE_CLOUD_API_KEY=<key id>
export CLICKHOUSE_CLOUD_API_SECRET=<key secret>
clickhousectl cloud service get <service id>   # サービスが見えれば、正しいキーで読めている
```

`clickhousectl` は、カレントディレクトリに `.clickhouse/credentials.json`（`clickhousectl cloud auth login` で保存されるファイル）があると、環境変数よりそちらを優先します。
`tools/chq.py` はリポジトリの最上位のディレクトリで実行し、そこに別の組織の認証情報を置かないようにします。

### 2. 変数を決める

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
```

`terraform.tfvars` を開き、`gcp_project_id` と `clickhouse_service_id` を書き換え、`topic_storage_regions` の行のコメントを外してサービスのリージョンにします。
ほかの値は既定のままで動きます。
主な変数は次のとおりです。
すべての変数と既定値は `terraform/variables.tf` にあり、値の誤りは `terraform plan` の時点で検出されます。

| 変数 | 既定値 | 決め方 |
|---|---|---|
| `gcp_project_id` | ― | ログを送るプロジェクトの ID |
| `clickhouse_service_id` | ― | 取り込み先のサービスの ID |
| `sink_filter` | プロジェクトの全ログ | 種類の絞り込みは ClickHouse 側で行うので、通常は変えない |
| `sink_exclusions` | なし | 量が多く ClickHouse で検索しないノイズを、シンクで除外する場合 |
| `topic_storage_regions` | 制限なし | ClickHouse Cloud のサービスと同じリージョンにする（例 `["asia-northeast1"]`）。リージョンをまたぐと配信に転送料がかかる |
| `topic_kms_key_name` | なし（Google が管理する鍵） | トピックを顧客管理の鍵（CMEK）で暗号化するとき |
| `clickpipes_auth` | `service_account_key` | `workload_identity` にすると、ClickPipes が管理するサービスアカウントで読み、鍵を作らない（Beta。サービスが対応している必要がある、[GCP Workload Identity](https://clickhouse.com/docs/integrations/clickpipes/security/gcp-workload-identity)） |
| `landing_ttl_days` | 7 | 取り込みの遅延、切り替えとバックフィル、照合とロールバックに必要な期間に余裕を加える |
| `logs_ttl_days` | 400 | ログの保持要件 |
| `pipe_seek_type` | `latest` | 新しい管理サブスクリプションの開始位置。トピックに保持がないので、通常は変えない |
| `pipe_replicas` など | 1 レプリカ、最小サイズ（推定で約 7 MB/s） | 検証向けの値。本番では [計画](02-planning.md) の「大きさの見積もり方」で決めた大きさと数にする |
| `clickstack_connection_id` | なし | ClickStack のソースとダッシュボードを作るとき（下の 4） |
| `gcs_route_filter` など | なし | 量が多く、数秒で届く必要のないログを Cloud Storage 経由で取り込むとき（下の 5） |

### 3. 計画を確かめてから適用する

```bash
terraform init
terraform plan
```

`plan` の出力で、作られるリソースとシンクのフィルタ（`filter`）を確かめます。
ClickStack を使わない場合、作られるリソースは 10 個です（削除時の待ち合わせ用の `terraform_data.subscription_cleanup` を含む。`service_account_key_file` を指定した場合は 9 個、`clickpipes_auth = "workload_identity"` の場合は 8 個）。
Cloud Storage 経由の経路も作る場合（手順 5）は、1 回目の適用で 10 個、2 回目の適用で 1 個増えます。

```bash
terraform apply
```

適用では次のことを行います。
ClickPipe の作成は最後です。
1 と 2 は互いに依存しないので、順序は決まっていません。

1. トピック、シンク、IAM、サービスアカウントを作る。
2. `sql/10`〜`sql/50` を実行し、テーブルと MV を作成する（`apply_schema = false` の場合はスキップする）。
   `gcs_route_filter` を指定した場合は、`sql/60` も実行する。
3. 既存の L0 を宛先にして ClickPipe を作る。

### 4. ClickStack のソースを作る（任意）

ClickStack の Team Settings の Connections で、このサービスへの接続の ID を調べます。
`terraform.tfvars` に `clickstack_connection_id` を書き足して、もう一度適用すると、L1 のログソースとサンプルのダッシュボード「Cloud Logging overview」が作成されます。

```bash
terraform apply
```

### 5. Cloud Storage 経由の経路も作る（任意）

量が多く、数秒で届く必要のないログは、Cloud Storage を経由させると、Pub/Sub の公開と配信の料金がかかりません（[設計](01-design.md) の「Cloud Storage を経由する経路」）。
`gcs_route_filter` を指定すると、フィルタに一致するログだけが Cloud Storage を経由し、残りのログは Pub/Sub を経由します。
Cloud Logging は Cloud Storage へ 1 時間ごとにファイルを書くので、この経路のログは 10 分から 1 時間 10 分ほど遅れて届きます。

```mermaid
flowchart LR
  LR["Log Router"]
  S1["Pub/Sub へのシンク<br/>フィルタに一致するログを除外"]
  S2["Cloud Storage へのシンク<br/>フィルタに一致するログだけ"]
  TP["Pub/Sub トピック"]
  B["バケット<br/>1 時間ごとのファイル"]
  CP1["ClickPipe<br/>Pub/Sub"]
  CP2["ClickPipe<br/>オブジェクトストレージ"]
  GL["gcl_gcs_landing_v1"]
  L0["gcl_landing_v1<br/>L0"]
  LR --> S1 --> TP --> CP1 --> L0
  LR --> S2 --> B --> CP2 --> GL --> L0
```

`terraform.tfvars` に次の 3 行を足します。

```hcl
gcs_route_filter    = "logName=\"projects/<project>/logs/requests\""   # Cloud Storage 経由にするログ
gcs_bucket_name     = "<bucket>"                                       # 全体で一意の名前
gcs_bucket_location = "asia-northeast1"                                # ClickHouse Cloud のサービスと同じリージョン
```

追加で作るリソースは次のとおりです。

| 場所 | リソース | 役割 | 定義 |
|---|---|---|---|
| Google Cloud | バケット | Cloud Storage へのシンクの送信先。ファイルは 7 日後に削除する（`gcs_object_retention_days`） | `terraform/gcs.tf` |
| Google Cloud | 通知用の Pub/Sub トピックとサブスクリプション、バケットの通知 | 新しいファイルをパイプに知らせる（[順不同モード](https://clickhouse.com/docs/integrations/clickpipes/object-storage/google-cloud-storage/unordered-mode)） | `terraform/gcs.tf` |
| Google Cloud | Cloud Storage へのシンク | フィルタに一致するログをバケットへ書く | `terraform/gcs.tf` |
| Google Cloud | Pub/Sub へのシンクの除外フィルタ（`via-cloud-storage`） | 同じログをトピックへ送らない | `terraform/gcp.tf` |
| Google Cloud | バケット、トピック、サブスクリプションの IAM | シンクの書き込み、通知の公開、ClickPipes の読み取り | `terraform/gcs.tf` |
| ClickHouse Cloud | テーブル `gcl_gcs_landing_v1` と MV | ファイルの行を L0 に渡す | `sql/60` |
| ClickHouse Cloud | オブジェクトストレージの ClickPipe | バケットのファイルを取り込む（2 回目の適用で作る） | `terraform/gcs.tf` |

適用は 2 回に分けます。
空のバケットには継続取り込みのパイプを作れず、Cloud Logging が最初のファイルを書くのは、シンクを作った約 1 時間後だからです。

```bash
# 1 回目：バケット、通知、シンク、テーブルと MV を作る
gcloud services enable storage.googleapis.com --project <project>
terraform apply

# 最初のファイルが書かれるまで待つ（次の時間の 7〜10 分ごろ）
gcloud storage ls "gs://$(terraform output -raw gcs_bucket)/"
```

最初のファイルが書かれたら、`terraform.tfvars` に次の行を足して、もう一度適用します。

```hcl
gcs_pipe_enabled = true
```

```bash
terraform apply
terraform output gcs_clickpipe_state   # Running
```

待っている間に書かれたファイルも取り込まれます。
ファイルの通知がサブスクリプションに残っていて、パイプは作成後にその通知から読むためです。
通知は 7 日で消えるので、2 回目の適用はそれまでに行います。

経路ごとの行数は、L1 の `MessageId` で見分けられます。
Cloud Storage 経由の行は `MessageId` が空です。

```sql
SELECT LogName, countIf(MessageId != '') AS via_pubsub, countIf(MessageId = '') AS via_gcs
FROM gcl.gcl_logs_v1
WHERE Timestamp > now() - INTERVAL 3 HOUR
GROUP BY LogName
ORDER BY LogName;
```

注意点：

- **導入のときに指定します。**
  既に Pub/Sub 経由で届いているログを後から `gcs_route_filter` に加えると、切り替えの前後のログが両方の経路に入るか、どちらにも入らないことがあります。
  シンクの作成や変更がすべてのログに効くまでに、数分かかるためです。
  欠損も重複も出さずに移すときは、[運用](07-operations.md) の「一部のログを Cloud Storage 経由に移す、Pub/Sub 経由に戻す」の手順を使います。
- `sink_exclusions` は、両方のシンクに適用されます。
- オブジェクトストレージの ClickPipe は、Pub/Sub の ClickPipe と同じ認証（`clickpipes_auth`）で読みます。
- オブジェクトストレージの ClickPipe の大きさは、最小（0.125 vCPU、0.5 GiB）で固定です。
- バケットは、ClickHouse Cloud のサービスと同じリージョンに置きます。
  別のリージョンに置くと、ファイルの読み出しにデータ転送の料金がかかります。
  ファイルの書き込みと読み出しには、Cloud Storage のオペレーションの料金もかかります（[Cloud Storage の料金](https://cloud.google.com/storage/pricing)）。
- `terraform destroy` は、ファイルが残っているバケットを削除できません。
  ファイルごと削除する場合は、`gcs_bucket_force_destroy = true` にして適用してから実行します。

### 6. 動作を確認する

```bash
terraform output clickpipe_state   # Running

# 遅延、詰まったバッチ、重複、遅延到着、解析の状態など（tools/chq.py は CH_SERVICE_ID を読む）
cd ..
export CH_SERVICE_ID=<service id>
python3 tools/chq.py verify/checks.sql
```

シンクから届いたログが L0 と L1 に入っていれば、取り込みは動いています。
ここで導入は完了です。
定期的な確認項目は [運用](07-operations.md) の「日常の確認」にあります。

## 作成後に設定を変える

| 変えるもの | 方法 |
|---|---|
| シンクのフィルタと除外、パイプのサイズ、ClickStack のソース | `terraform.tfvars` を変えて `terraform apply` |
| L0、L1、集計テーブルの TTL | `ALTER TABLE ... MODIFY TTL`（[運用](07-operations.md) の「保持期間を変える」）。`terraform.tfvars` の値は、作り直すときのために合わせておく |
| L1 の列や解析の内容 | [運用](07-operations.md) の手順（MV の `MODIFY QUERY`） |

## リソースを削除する

```bash
cd terraform
terraform destroy
cd ..
export CH_SERVICE_ID=<service id>
python3 tools/chq.py -q "DROP DATABASE IF EXISTS gcl SYNC"
```

- `terraform destroy` は、Terraform が作ったリソースだけを削除します。
- 先にパイプを削除してからデータベースを削除します。
  逆の順だと、削除までの間にパイプの INSERT が失敗し続けます。
- ClickPipe を削除すると、ClickPipes が管理サブスクリプションを非同期で削除します。
  `terraform destroy` は、その削除が終わるのを待ってから（`tools/wait_subscriptions_gone.py`、最大 5 分）、鍵と権限を削除します。
  待たずに鍵や権限を消すと、管理サブスクリプションが削除済みのトピック（`_deleted-topic_`）を指したまま残りました。
  5 分を過ぎても消えない場合、destroy は警告を出して先へ進みます。
  表示された `gcloud pubsub subscriptions delete` のコマンドで、残った管理サブスクリプションを削除します。
- `sql/` で作ったデータベース `gcl` は Terraform の管理外なので、`DROP DATABASE` で削除します。
- 削除したカスタムロールは削除済みの状態で残り、7 日以内なら復元できます。
  完全に削除されるまで、同じ ID では作り直せません（[カスタムロールの削除](https://cloud.google.com/iam/docs/creating-custom-roles#deleting-custom-role)）。
  続けて試す場合は `clickpipes_role_id` を変えます。

### パイプだけを削除する場合

- 止めたパイプの管理サブスクリプションは残り、メッセージが蓄積し続けます。
  使わないパイプは削除します。
- パイプを削除しても、宛先テーブルとエラーテーブルは残ります。
  不要な場合は別途削除します。
