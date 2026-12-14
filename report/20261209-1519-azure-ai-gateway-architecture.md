# 全社 AI API 基盤：Azure 推奨アーキテクチャ

**作成日**: 2026-12-09  
**位置づけ**: 9 件の機能要件に対する推奨構成と、検証済みのパイロット構成をまとめた文書です。

## 結論

**社内アプリ → 共通 APIM → Azure OpenAI Responses API を推奨します。** パイロットでは、APIM が認証と従業員・部署別のトークン上限を担当し、Azure OpenAI を直接呼び出します。会話履歴は非公開の Azure Functions が暗号化して Azure Cosmos DB に保存し、利用量は Azure Monitor Workbooks で可視化します。

- **共通 APIM を入口にする案**です。モデルを部署間で共用できるかは現行運用を確認して判断します。部署・アプリ別の従量課金については、求められる請求の形を確認し、共用構成では実績に応じた社内配賦を候補にします。
- **初期の公開範囲**は、入力だけで完結するテキスト推論です。Responses API は既定で `store=true` とし、明示的な `store=false` は尊重します。既存 SDK を使う場合は、許可する操作と入力項目を明文化します。
- **Azure OpenAI 側の CMK は 2026-12-14 に適用・検証済み**です。既存 Foundry `aif-foundryobs-jyenh` に、専用 Vault `kv-aoai-bc3735c06ac9` の鍵 `openai-cmk` を設定し、`Microsoft.KeyVault` と `Succeeded` を確認しました。合成データで Responses API の `store=true` による保存・取得・削除と、`store=false` による推論成功・取得不可（404）を確認し、検証データは削除済みです。既存の 11 デプロイはすべて `Succeeded` のままです。適用範囲はサービス管理ストレージに保存する対象データの保存時暗号化です。**Microsoft 側からの閲覧不可という要件に関し、ZDR（Zero Data Retention）は現在別途検討中**です。

## 論理構成

### 検証済みのパイロット構成

対象は標準 OpenAI SDK から呼び出す `POST /secure-openai/v1/responses` です。

```mermaid
flowchart LR
    App["利用アプリ<br/>標準 OpenAI SDK"]
    Entra["Microsoft Entra ID"]
    APIM["Azure API Management<br/>認証・個人／部署別上限・推論の転送"]
    Graph["Microsoft Graph<br/>Entra ID の部署属性"]
    Model["Azure OpenAI<br/>Responses API・CMK 適用済み"]
    OpenAIState["OpenAI サービス管理ストレージ<br/>CMK で保護された会話履歴"]
    Functions["非公開の Azure Functions<br/>会話履歴の取得・暗号化保存"]
    ConversationStore["Azure Cosmos DB<br/>暗号化した会話履歴"]
    KV["Azure Key Vault（Functions 用）<br/>会話のデータ暗号化鍵を保護"]
    OpenAIKV["Azure Key Vault（OpenAI CMK 専用）<br/>openai-cmk・公開アクセス無効"]
    Logs["Log Analytics<br/>本文を含まない利用ログ"]
    Workbook["Azure Monitor Workbooks<br/>利用者・アプリ・モデル別の集計"]

    App -->|トークン取得| Entra
    App -->|Entra ID トークン付きリクエスト| APIM
    APIM -->|認証済みユーザーの部署を照会| Graph
    APIM -->|1. 推論前に prepare を呼び出す| Functions
    APIM -->|2. 推論を直接呼び出す・store は既定 true| Model
    Model -->|3. 推論結果を返す| APIM
    APIM -->|4. 推論成功後に commit を呼び出す・会話保存が有効な場合のみ| Functions
    Functions -->|履歴を読み書き| ConversationStore
    Functions -->|鍵のラップ・アンラップ| KV
    Model -.->|CMK の鍵アクセス・マネージド ID| OpenAIKV
    Model -->|store=true の場合のみ履歴を保存| OpenAIState
    APIM -->|利用者・モデル・トークン数を記録| Logs
    Logs -->|KQL で集計| Workbook
```

点線は CMK の鍵アクセスを表し、会話データの保存経路ではありません。OpenAI 用と Functions 用の Key Vault は別リソースです。`store=true`（既定）の場合は OpenAI のサービス管理ストレージと自社 Cosmos DB の両方に履歴を保存します。明示的な `store=false` の場合は、どちらにも会話履歴を保存しません。OpenAI 側の CMK はサービス管理ストレージの対象データを保護します。

1. **推論前**：APIM が Entra ID トークンを検証して個人枠を確認し、マネージド ID で Microsoft Graph から `department` を取得して部署枠を確認します。いずれかの枠を使い切っていれば `403` を返し、推論しません。部署が未登録の場合は個人枠だけを適用します。
2. **推論**：APIM が Functions の `prepare` を呼び、入力の検証と必要な履歴の復元を行います。APIM はその入力を使い、Azure OpenAI をマネージド ID で直接呼び出します。Azure OpenAI には利用者の `store` を転送し、省略時は `true`、明示的な `false` はそのまま送ります。
3. **推論成功後**：Azure OpenAI から `200` が返ると、APIM はリクエスト ID、利用者・アプリ ID、実際のモデルと入出力トークン数を Log Analytics に記録します。会話保存が有効な場合、**APIM が Functions の `/api/responses/commit` を同期で呼び出し**、Functions が入出力を暗号化して Cosmos DB に保存します。APIM は保存成功を確認してから推論結果をアプリに返します。アプリが `store=false` を指定した場合は `commit` を呼び出しません。履歴の取得・検索は同じ API の別操作で行い、推論枠の対象外です。

利用ログの APIM リクエスト ID と、会話継続に使える W3C `traceparent` のトレース ID は別です。利用量の可視化にアプリからの `traceparent` は不要です。別の監査 API `/openai/v1/responses` はこの図の対象外です。

### 本番に向けた案（パイロットと別）

| 項目 | 方針・候補 |
| --- | --- |
| 利用アプリ → APIM | パイロットは Developer SKU です。本番の初期候補は [APIM Standard v2](https://learn.microsoft.com/azure/api-management/v2-service-tiers-overview) とし、社内ネットワークから [APIM の受信 Private Endpoint](https://learn.microsoft.com/azure/api-management/private-endpoint) に接続し、APIM の公開ネットワークアクセスを無効にする案です。 |
| APIM → Azure OpenAI | APIM の送信 VNet 統合からモデル側の Private Endpoint に接続し、Private DNS を構成します。通常の推論権限は APIM のマネージド ID に限定します。モデル側の公開ネットワークアクセスとローカル認証を無効にします。APIM は承認済みの論理名だけを実際のデプロイに対応付けます。 |
| 部署の取得元をユーザー管理テーブルに変更 | 未実装の代替案です。既存の Functions `prepare` 内で `tid` と `oid` をキーにテーブルを読み、`departmentId` を返します。APIM は `prepare` の直後、Azure OpenAI に転送する前に部署枠を確認します。Graph による部署照会を置き換えるため、Functions の呼び出しは増えません。本人確認には引き続き Entra ID を使用します。 |
| 部署・アプリ別の社内配賦 | 未実装です。社内配賦を選ぶ場合は、部署別の利用実績を集計できるようにしたうえで、Cost Management Exports から Azure Storage に出力した課金明細と照合します。 |
| Azure OpenAI の CMK（適用済み） | Responses API の `store=true`（既定）でサービス管理ストレージに保存される対象データには、Foundry リソース側に設定する CMK が適用されます。[configure-openai-cmk.ps1](../scripts/configure-openai-cmk.ps1) で専用 Vault `kv-aoai-<suffix>` と鍵 `openai-cmk` を作成して設定・確認します。Functions が会話本文の暗号化に使う鍵と、自社 Cosmos DB の暗号化設定とは別です。明示的な `store=false` の転送も尊重します。 |

## 機能要件

| # | カテゴリ | 要件 |
| --- | --- | --- |
| 1 | 可視化 | 誰が・どの AI を・どれくらい使っているかを見えるようにする |
| 2 | 利用制限 | 従業員単位・部署単位で利用量の上限を設定する |
| 3 | 課金 | 部署ごと・アプリケーションごとに従量で課金する |
| 4 | 迅速な提供 | 複数部署へ早くモデルを提供する。リソースグループごとに発生している作業を減らしたい（デプロイはスクリプト化済みだが、まだ工数が多い） |
| 5 | 利用制御 | 望ましくない使い方をインフラ側で止める。たとえば API は提供しつつ、Code Interpreter などの自由度が高い機能だけを制限する |
| 6 | 会話データ保存 | 複数の会話にまたがってデータを保存できる共通部品を検討する |
| 7 | 暗号化 | GPT の Responses API を使うとき、Customer Managed Key で暗号化し、Microsoft 側からも内容を見られないようにする（実施が決まっている） |
| 8 | セキュリティ | プロンプトインジェクションなどへの対策 |
| 9 | 契約確認 | データ保存や学習への利用など、契約内容を確認する |

## 機能要件ごとの回答

要件番号は[機能要件](#機能要件)と対応します。「内容」では Azure の設定、作成する処理、判断前に確認する事項を区別します。

| 要件 | サービス | 内容 |
| --- | --- | --- |
| 1. 誰が・どの AI を・どれくらい使ったかを可視化 | Microsoft Entra ID、APIM、Azure Monitor | **パイロット実装**：APIM が検証済みの利用者・アプリ ID と、推論応答のモデル・入出力トークン数を同じ利用ログに記録します。Log Analytics で APIM のリクエスト ID を使って二重計上を防ぎ、Azure Monitor Workbook で集計します。詳細は[要件 1 のパイロット](#要件-1利用状況の可視化パイロット)を参照してください。 |
| 2. 従業員単位・部署単位で利用量の上限を設定 | Microsoft Entra ID、Microsoft Graph、APIM | **パイロット実装**：同じ Responses API に [`llm-token-limit`](https://learn.microsoft.com/azure/api-management/llm-token-limit-policy) を適用し、従業員と、その従業員が所属する部署の両方に月間トークン上限を設定します。詳細は[要件 2 のパイロット](#要件-2従業員部署別の月間上限パイロット)を参照してください。 |
| 3. 部署・アプリケーションごとに従量で課金 | APIM、Azure Monitor、Azure Cost Management、Azure Storage（社内配賦案） | **先に請求の形を確認**：利用実績に応じた社内配賦で足りるか、Azure の請求自体を分ける必要があるかを確認します。社内配賦なら、**KQL で部署・アプリ別の利用量を集計**し、Cost Management Exports で課金明細を Azure Storage に出力します。**利用量と課金明細をリソース・期間・費目で照合し、費目別の利用割合で各部署・アプリの負担額を計算する処理を作成**します。入力と出力など単価の異なる費目や、利用量で按分できない費用の扱いは別に決めます。Azure の請求を分ける場合は、契約上の請求単位とリソース配置を確認します。 |
| 4. 複数部署へ早くモデルを提供し、リソースグループごとの作業を削減（デプロイはスクリプト化済み） | 現行運用の確認後に決定 | **先に現行運用を確認**：リソースグループごとにモデルをデプロイする理由、既存スクリプトの対象範囲と前後に残る作業、各作業の担当者・所要時間・承認待ちを確認します。分離を維持する必要があれば、残作業の標準化・自動化を検討します。共用できる場合は、Azure OpenAI のデプロイと APIM の共通 API の再利用を候補にします。 |
| 5. API を提供しつつ、Code Interpreter など望ましくない使い方をインフラ側で制限 | APIM、Azure Private Link、Azure OpenAI | **入力スキーマとポリシーを作成**：許可する API 操作と入力項目を決め、JSON スキーマと APIM の `validate-content` で Code Interpreter などの許可外の指定を拒否します。制御を迂回されないよう、**ネットワーク・認証を設定**します。Azure OpenAI の公開ネットワークアクセスとローカル認証を無効にし、Private Endpoint 経由に限定します。Azure RBAC で通常の推論権限を APIM のマネージド ID に限定し、ロールの継承も含めて利用者・アプリに直接の推論権限がないことを確認します。 |
| 6. 複数の会話にまたがってデータを保存できる共通部品を検討 | APIM、Azure OpenAI Responses API、Azure Functions、Azure Cosmos DB、Azure Key Vault、Azure Monitor / Log Analytics（監査） | **既定の `store=true` では OpenAI と Cosmos DB の両方に保存し、明示的な `store=false` は両方で尊重します。** Responses API が保持する履歴だけでは、独立した複数の会話からユーザー別の参照権限を確認して履歴を検索・選択できないため、共通の Azure Functions による暗号化と、自社管理の Azure Cosmos DB への保存も維持します。会話継続と履歴検索の参照元は従来どおり共通ストアです。要件 7 の CMK は OpenAI 側の対象データに適用され、Cosmos DB の履歴には適用されません。**監査目的で入出力の全文を後から検索・照合する場合**は、`App → APIM → Azure OpenAI` の経路を維持し、[APIM 標準の LLM ログを Azure Monitor / Log Analytics に送る方式](https://learn.microsoft.com/ja-jp/azure/api-management/api-management-howto-llm-logs)を第一候補とします。公開手順は Chat Completions が前提のため、まず非ストリーミングの Responses API で、長文を含む監査対象の入出力を相関 ID で照合・復元できるかを検証し、保持期間と閲覧権限も確認します。[Azure Monitor のリソースログは無損失を保証しない](https://learn.microsoft.com/ja-jp/azure/azure-monitor/platform/resource-logs)ため、欠落を許容しない場合や永続化の成功が応答の条件となる場合は、APIM の `send-request` で監査保存専用 API を同期呼び出しする方式を別途検討します。 |
| 7. GPT の Responses API に CMK を適用し、Microsoft 側からも内容を見られないようにする（実施決定） | Azure Key Vault、Azure OpenAI（対象データの保存時暗号化） | **Azure OpenAI 側の会話保持を利用する場合（`store=true`、既定）に、保存された対象データに適用します。** 明示的な `store=false` では OpenAI 側に会話履歴を保存しません。**[CMK の適用範囲](https://learn.microsoft.com/azure/foundry/concepts/customer-managed-keys#responses-api-service-managed-storage)**：Responses API がサービス管理ストレージに保存する対象データを、顧客が Key Vault で管理する鍵で暗号化します。鍵の利用を許可された Azure OpenAI サービスは読み出し時に復号します。要件 6 の Cosmos DB は別の保存先です。**CMK は保存時の暗号化であり、Microsoft 担当者による閲覧を技術的に不可能にするものではありません。** データを保持しないための ZDR（Zero Data Retention）は別途検討中です。なお、[Microsoft の通常運用では、担当者が顧客データを閲覧することは想定されていません](https://learn.microsoft.com/azure/security/fundamentals/customer-lockbox-overview)。 |
| 8. プロンプトインジェクションなどへの対策 | Microsoft Foundry、APIM・Azure AI Content Safety（追加検査が必要な場合） | **まずモデルのデプロイメントに [Foundry のガードレール](https://learn.microsoft.com/azure/foundry/openai/how-to/responses)を設定**します。Responses API では、ユーザー入力への攻撃、設定を有効にした場合の外部文書への攻撃、入出力の有害コンテンツ（ヘイト・性的内容・自傷・暴力）を検査できます。必要な検査対象と遮断基準を設定し、**モデル側だけで満たせるなら、APIM に同じ検査・遮断を実装する必要はありません**。Azure OpenAI に送る前に遮断する必要がある場合や、モデル側でカバーできない検査がある場合に限り、APIM を通る内容を [`send-request`](https://learn.microsoft.com/azure/api-management/send-request-policy) で [Prompt Shields](https://learn.microsoft.com/azure/ai-services/content-safety/quickstart-jailbreak) や [Analyze Text](https://learn.microsoft.com/azure/ai-services/content-safety/quickstart-text) に送り、結果に基づく遮断を APIM ポリシーに実装します。 |
| 9. データ保存や学習への利用などの契約内容を確認 | Azure OpenAI（契約・データ取扱いの確認対象） | **学習利用**：[Microsoft 製品条項（Use of Content for Training）](https://www.microsoft.com/licensing/terms/product/ForOnlineServices/all)では、顧客の文書化された指示がない限り、入力・応答などの顧客データを生成 AI の基盤モデルの学習に使いません。[Azure OpenAI のデータプライバシー資料](https://learn.microsoft.com/azure/foundry/responsible-ai/openai/data-privacy)でも同じ方針が示されています。**保存・保持**：Responses API は既定で `store=true` とし、OpenAI と共通ストアの保持・削除をそれぞれ管理します。明示的な `store=false` でも不正利用監視などを含めた一切の保持停止は保証しません。ZDR（Zero Data Retention）は要件 7 と同じく別途検討中です。 |

### 要件 1：利用状況の可視化パイロット

- `POST /secure-openai/v1/responses` が対象です。利用者は Entra ID の `tid` と `oid`、呼び出し元アプリは `azp` で識別します。対象は Entra ID で認証した呼び出しに限り、サブスクリプションキーで認証する監査 API は対象外です。利用者の表示名・部署との対応情報は未設定です。
- Azure OpenAI が HTTP 200 を返した時点で、APIM が `context.RequestId`、モデル名、入出力トークン数を `ApiManagementGatewayLogs` に記録します。入力・応答本文や認証情報は利用ログに出しません。会話の保存を無効にした呼び出しも集計し、保存結果とは独立です。アプリ側の変更や `traceparent` は不要です。この ID は 1 リクエストの照合用で、Cosmos DB の会話用 W3C トレース ID とは別です。
- Azure Portal の Azure Monitor Workbooks で **Secure Azure OpenAI Usage** を開くと、過去 7 日間の利用者・アプリ・モデル別のリクエスト数、入出力・合計トークン数を確認できます。トークン数が欠けたリクエストは欠損件数に表示し、トークンの合計には加えません。[集計 KQL](../scripts/secure-ai-usage.kql)はログと利用量を結合せず、APIM リソースとリクエスト ID で重複排除します。再配置には [Workbook デプロイスクリプト](../scripts/deploy-secure-ai-usage-workbook.ps1) を使用します。
- サンプリングは 100% に設定していますが、Azure Monitor のリソースログは配送の完全性を保証しません。この集計は利用状況の可視化用で、請求の原簿ではありません。

### 要件 2：従業員・部署別の月間上限パイロット

- `POST /secure-openai/v1/responses` に、従業員 **100,000 トークン/月**、部署 **100 トークン/月（検証用）**を設定します。従業員キーは認証済みの `tid` と `oid` を使用します。部署キーは `tid` と、Entra ID の「ジョブ情報 → 部署」から取得した値（前後の空白除去・大文字化）を使用します。同じ部署の利用者は枠を共有します。クライアントから部署を送る必要はありません。
- APIM のシステム割り当てマネージド ID に Microsoft Graph のアプリケーション権限 `User.Read.All` を付与し、`GET /users/{oid}?$select=department` で取得します。部署が空欄なら個人枠だけを適用します。Graph 照会失敗時は部署枠を迂回せず、`503` を返します。部署名の変更で枠が分かれるため、本番では部署コードなどの変更されにくい識別子を検討します。
- APIM は応答の実トークン数を使って、ゲートウェイごとに集計します。上限をまたぐリクエストは成功することがあり、その後の推論リクエストは `403` になります。部署枠の検証では、3 回の推論で合計 128 トークンを消費し、次のリクエストが `403` になること、および上限到達後も保存済み会話を閲覧できることを確認しました。月間上限は UTC の月初にリセットされます。
- 上限値は [APIM ポリシー XML](../scripts/secure-responses-quota.xml) で管理します。会話履歴の取得・検索や別の監査 API にこの上限は適用しません。

### 要件 6：会話をまたぐデータ保存の実装案

- **APIM ポリシー案**：保存用 API 操作を設け、[ポリシー式](https://learn.microsoft.com/azure/api-management/api-management-policy-expressions) `@(Guid.NewGuid().ToString("N"))` で `id` を生成します。[`send-request`](https://learn.microsoft.com/azure/api-management/send-request-policy) で Cosmos DB に保存し、成功したら `id` を返します。別の会話でアプリが `id` を渡すと、APIM が参照権限を確認してデータを取得し、新しい `input` に加えます。Cosmos DB へのアクセスには APIM のマネージド ID を使い、[REST API の認証ヘッダー](https://learn.microsoft.com/rest/api/cosmos-db/access-control-on-cosmosdb-resources)を組み立てるポリシーを書きます。
- **アプリ側の共通モジュール案**：モジュールが `id` の生成、Cosmos DB への保存、参照権限の確認と取得を担います。アプリが取得データを新しい `input` に加えて APIM に送ります。Cosmos DB へのアクセスにはアプリのマネージド ID を使い、APIM は `store=false` を固定して転送します。
- **共通**：Cosmos DB はパーティションキーと `id` の組み合わせでレコードを識別します。同じ組み合わせで[新規作成](https://learn.microsoft.com/rest/api/cosmos-db/create-a-document)すると `409` が返り、既存データは上書きされません。保持期限と削除は共通ストア側で管理します。

#### 要件 6：会話再利用の検証環境

**標準 SDK の入口**：利用アプリは OpenAI SDK の接続先を APIM の `https://<gateway>/secure-openai/v1/` に設定し、既存の Entra `Memory.Access` トークンで `responses.create(model="gpt-5.6-sol", input="…")` を呼びます。APIM が認証し、Azure OpenAI を直接呼び出します。共通サービス（非公開の Azure Functions）は履歴の取得・暗号化保存だけを担当します。アプリによる独自の保存 API 呼び出しは不要です。直前の `response.id` を標準の `previous_response_id` で渡すと会話を続けられます。保存済み応答を起点に複数の呼び出しを行うと、それぞれ独立した分岐になります。ID なしの呼び出しは新規開始で、他の会話は自動注入しません。

この入口は非ストリーミングのテキスト生成に対応します。ツール、画像、標準 API の全操作には対応しません。`store` の省略または `store=true` では OpenAI と共通ストアの両方に履歴を保存します。`store=false` を指定した応答はどちらにも会話履歴を保存せず、後から `previous_response_id` で参照できません。既存の `/openai/v1/responses`（監査ルート）は今回の変更対象外で、そのまま利用できます。標準 SDK による実機確認は [test-secure-responses.py](../scripts/test-secure-responses.py) で行います。

**2026-12-14 の適用・検証**：Functions の ZIP を更新し、配置中だけ許可した公開アクセスを `Disabled` に戻したことを確認しました。APIM の既存認証・利用上限は変更していません。合成データで `store` の省略と `true` 指定の両方について、OpenAI と共通ストアから同じ応答 ID・本文を取得し、共通ストアのユーザー別検索にも一致することを確認しました。`false` 指定では推論が成功し、両ストアからの取得は 404 でした。単体テスト 10 件と、標準 SDK の分岐会話・`traceparent` による 3 ターン継続・保存無効の回帰テストも成功しました。両ストアを照合した検証の OpenAI 側の応答は削除し、共通ストアの合成履歴は既存の 30 日 TTL に従います。

```python
from openai import OpenAI

client = OpenAI(base_url="https://<gateway>/secure-openai/v1/", api_key=entra_access_token)
first = client.responses.create(model="gpt-5.6-sol", input="京都駅で14時に打ち合わせです。")
next_turn = client.responses.create(
    model="gpt-5.6-sol",
    input="じゃあ、お昼は何時に食べれば余裕がある？",
    previous_response_id=first.id,
)
```

保存するリクエストでは、推論成功後に Cosmos DB への書き込みが成功した場合だけ APIM が結果を返します。OpenAI 側の保存と Cosmos DB への保存は原子的ではなく、Cosmos DB の保存失敗時でも OpenAI 側に履歴が残る場合があります。両ストアの保持期限と削除は独立しており、一方の削除は他方に連動しません。Functions から APIM や Azure OpenAI を再度呼ぶ経路はありません。

**`traceparent` での会話継続**：1 つの会話では W3C `traceparent`（バージョン `00`）の `trace-id` を固定し、呼び出しごとに異なる `span-id` を使います。APIM は受信値を内部ヘッダーで Functions に渡します。Functions はテナント・利用者・呼び出しアプリの同じパーティション内で `traceId` に対応する最新応答を引き、`previous_response_id` を省略しても履歴を復元します。応答文書に `traceId` を記録し、最新応答のポインターと一緒に書き込みます。並行更新や最新応答と矛盾する `previous_response_id` は HTTP 409 です。`traceparent` を送らない呼び出しは従来どおりで、`store=false` はポインターを更新しません。OpenTelemetry Distro は不要です。

APIM は Entra ID トークンからテナント・利用者・呼び出しアプリを確定し、Functions はこの組み合わせのパーティション内でのみ参照します。Functions は保存ごとに新しい DEK で本文を AES-256-GCM 暗号化し、Key Vault の鍵で保護した DEK と暗号文を Cosmos DB の `secure-conversations` に保存します。本文は Cosmos DB で全文検索できません。保持期間は最終更新から 30 日です。部署単位の共有、MCP、SharePoint、既存検索画面との統合は対象外です。

パイロットのデプロイと動作確認（PowerShell 7）:

```powershell
.\scripts\deploy-secure-memory.ps1 -ApplicationId '0e1079f1-87bd-4c55-acfa-ec21feac9f90'
uv run --no-project --with openai python .\scripts\test-secure-responses.py 'https://apim-llm-audit-bc3735c06ac9.azure-api.net/secure-openai/v1/' '0e1079f1-87bd-4c55-acfa-ec21feac9f90'
```

Functions の ZIP 配置は、Function App の SCM プライベートエンドポイントに到達できる VNet 内の端末またはランナーで実行します。リソースを作成済みで、ZIP 配置からやり直す場合は `deploy-secure-memory.ps1` に `-Resume` を付けます。公開アクセスを有効にする必要はありません。

**ローカル検証アプリ**では、同じ APIM API の `POST /secure-openai/v1/history/search` で入力・出力の部分一致検索を行い、結果を選ぶと `GET /secure-openai/v1/responses/{responseId}/history` で、その応答時点までの入力・出力を表示します。同じ会話でも保存時点が異なれば別の結果に出ます。検索は書き込み時と同じ利用者・呼び出しアプリの履歴だけを、ページ単位で復号して照合します。途中のページに一致がなくても、続きがあれば「次のページを検索」で続けられます。検索用の平文は保存しません。これらは検証用の追加操作であり、OpenAI の標準操作ではありません。`store=false` で保存しなかった応答は検索・表示できません。

旧 `/memory/v1` と `/secure-memory/v1` は廃止済みです。既存データは削除していません。検証アプリは次のコマンドで起動し、表示された URL を `#` 以降も含めてブラウザーに開いてください。トークン取得に同意が必要な場合だけ、先に `az login` を実行します。

```powershell
az login --scope 'api://0e1079f1-87bd-4c55-acfa-ec21feac9f90/Memory.Access'
.\scripts\start-memory-search.ps1 -ApplicationId '0e1079f1-87bd-4c55-acfa-ec21feac9f90'
```

#### 要件 6：監査ログの設定と検証

会話再利用とは別に、既存の Foundry モデルをバックエンドに、新規 RG の APIM Developer と Log Analytics で標準 LLM ログを検証します。検証用 API はサブスクリプションキーを必須とし、Azure OpenAI への認証には APIM のシステム割り当てマネージド ID を使います。入力は合成データに限定します。Cosmos DB や保存専用 API は、この検証では作成しません。

APIM とワークスペースの作成完了後、PowerShell 7 で [configure-llm-audit-pilot.ps1](../scripts/configure-llm-audit-pilot.ps1) を実行すると、APIM の Responses 操作と診断設定を構成し、既存モデルへの推論と Log Analytics 上の相関を確認します。設定は `.env\env` から読み取り、モデルデプロイ名は引数で指定します。

```powershell
.\scripts\configure-llm-audit-pilot.ps1 -Deployment 'gpt-5.6-sol'
```

2026-12-11 の検証では、既存の `gpt-5.6-sol` に対し、APIM 経由の Responses API が HTTP 200 を返すことを確認しました。Log Analytics の `ApiManagementGatewayLlmLog` では、同一の `CorrelationId` で短い合成入力と応答を照合できました。さらに、41,142 バイトの合成入力は 3 件に分割して記録され、`SequenceNumber` 順に連結すると元の全文と一致しました。同じ `CorrelationId` の応答も照合できました。この結果は非ストリーミングの試験条件での確認であり、未試験の入力形式やログ配送の無損失を保証するものではありません。

#### 要件 6：`send-request` による同期監査の追加検証

`App → APIM → Azure OpenAI` の経路と標準 LLM ログは維持します。Responses 操作の Inbound と Outbound に [`send-request`](https://learn.microsoft.com/ja-jp/azure/api-management/send-request-policy) をそれぞれ追加し、転送直前の入力と Azure OpenAI から受信した応答を、同じ APIM リクエスト ID の別アイテムとして Cosmos DB に保存します。保存先が HTTP 201 を返さなければ、推論前は転送せず、推論後は正常応答を返しません。推論後の保存失敗でも、モデルがすでに実行済みの場合があります。APIM は同じ推論を自動では再実行しません。

検証サブスクリプションでは Free Tier が拒否されたため、[Cosmos DB for NoSQL Serverless](https://learn.microsoft.com/ja-jp/azure/cosmos-db/serverless) を 1 リージョンに作成しました。固定 RU/s は設定せず、消費 RU とストレージに課金されます。コンテナーの検証用 TTL は 30 日です。アカウントキーは無効で、APIM のマネージド ID に対象コンテナーへのアイテム作成権限を付与しました。

当初、Azure Policy が Cosmos DB の公開アクセスを無効にしていたため、VNet 未接続の APIM からの保存は HTTP 403 で拒否されました。2026-12-12 に既存 APIM Developer を外部 VNet モードで接続し、Cosmos DB の Private Endpoint と Private DNS を追加しました。Cosmos DB の公開アクセスは無効のままです。合成データによる正常系で、入力・応答の両方に対する Cosmos DB の `201 Created` と保存本文の一致を確認し、APIM の応答が HTTP 200 になることを確認しました。Log Analytics の設定は維持しています。Private Endpoint 経由の独立した読み戻しは未実施です。

[configure-cosmos-audit-pilot.ps1](../scripts/configure-cosmos-audit-pilot.ps1) は、ネットワーク接続を構成した後にポリシーを適用します。入力・出力それぞれについて、Cosmos DB の `201 Created` と、返されたアイテムの ID・リクエスト ID・本文の一致を確認します。独立した読み戻しを行う場合は、Private Endpoint に到達できる端末から `-VerifyReadback` を追加します。保存用 JSON が 2,000,000 バイトを超える場合は保存・正常応答を行わず、入力超過で HTTP 413 を確認しました。この検証は非ストリーミングのみで、WORM や Azure OpenAI 側で発生した未受信の応答まで保存できることは保証しません。
