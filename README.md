# AI_APIM_Basic

Azure API Management と Azure OpenAI Responses API を使った共通 AI API 基盤のパイロットです。構成、検証結果、実行手順は[アーキテクチャ設計書](report/20261209-1519-azure-ai-gateway-architecture.md)を参照してください。実装・検証用ファイルは [scripts](scripts/) にあります。

## 最小構成と概算費用

### 現行のパイロット機能を維持する最小構成

ここでの「最小」は、Entra ID 認証、個人・部署別トークン上限、暗号化した会話履歴、利用量の可視化を維持する構成です。単に推論を中継するだけの最安構成ではありません。[Bicep](infra/main.bicep) と後述の構築スクリプトをすべて実行した状態を対象にします。

| リソース | 最小構成・役割 |
| --- | --- |
| Azure API Management | **Developer 1 ユニット**、外部 VNet モード。認証・利用上限・モデルへの転送を担当。入口はパブリック HTTPS。 |
| Azure OpenAI / Foundry | 別リソースグループの既存アカウントと **Responses API 対応モデル 1 デプロイ**を再利用。推論費は別途発生。 |
| Microsoft Entra ID / Microsoft Graph | 単一テナントの API アプリ登録 1 件、検証ユーザー、`Memory.Access` スコープ、APIM への `User.Read.All` 権限。 |
| Azure Functions | **Flex Consumption の従量実行、Always Ready なし**で 1 アプリ。入力の検証、会話履歴の取得・暗号化保存を担当。 |
| Azure Cosmos DB | **NoSQL Serverless、単一リージョン**。会話履歴などを保存し、コンテナーの TTL は 30 日。 |
| Azure Key Vault / Storage | ソフトウェア保護の RSA 鍵を置く Key Vault **2 個**（Functions 用と Azure OpenAI CMK 用）と、Functions 用 **Standard LRS StorageV2** 1 個。 |
| ネットワーク | VNet 1 個、サブネット 3 個、APIM 用 NSG。**Private Endpoint 4 個**（Cosmos DB・Key Vault・Blob・Functions）と **Private DNS ゾーン 4 個**。Functions の SCM 用 DNS レコードは同じゾーンを使用。 |
| 監視 | **Log Analytics 従量課金、保持 30 日**と利用量表示用 Workbook 1 個。 |

現行の推論経路は、クライアントが `store=false` を指定しても Functions の `prepare` を呼びます。会話保存を使わないだけでは Functions・Cosmos DB・Key Vault を構成から外せません。APIM Consumption への置き換えも、現行の VNet 接続をそのまま維持する変更ではありません。

### 月額の目安

**少量の検証利用なら、基盤は月額約 80～90 米ドル（約 12,000～13,500 円）＋ Azure OpenAI の推論費**が目安です。リクエストがなくても、APIM・Private Endpoint・Private DNS の固定費だけで約 79.23 米ドル/月かかります。

前提は **East US 2、月 730 時間、従量課金の公開 USD 単価、税別**です。料金確認日は **2026-12-12**、円換算は予算説明用に **1 米ドル = 150 円**と仮定しています。契約割引や無料クレジットは含めず、Functions のみ適用可能な月間無料枠を利用する想定です。

| 費目 | 概算 USD/月 | 計算・利用量の前提 |
| --- | ---: | --- |
| APIM Developer | 48.03 | 0.0658 USD/時 × 730 時間 × 1 ユニット。 |
| Private Endpoint | 29.20 | 0.01 USD/時 × 730 時間 × 4 個。処理データ量の課金は別。 |
| Private DNS ゾーン | 2.00 | 最初の 25 ゾーンの単価 0.50 USD/ゾーン月 × 4 個。DNS クエリは別途、0.40 USD/100 万回が目安。 |
| Functions Flex Consumption | 0.00 | オンデマンドの月 25 万実行・10 万 GB 秒の無料枠内。他アプリとサブスクリプション単位で共有するため、枠が残っていることが条件。 |
| Cosmos DB Serverless | 0.50 | 月 100 万 RU × 0.25 USD/100 万 RU ＋ 保存 1 GB × 0.25 USD/GB 月。RU は API 呼び出し回数ではなく、読み書き・検索の消費量。 |
| Log Analytics | 2.76 | 課金対象のログ取り込みを月 1 GB、2.76 USD/GB と仮定。無料枠は差し引かず、保持は設定どおり 30 日。 |
| Storage・Key Vault・少量の通信など | 1～5 | 少量データ・少量操作の予算枠。DNS クエリ、Private Endpoint の処理データ量などもここに含める。 |
| **基盤合計（推論費を除く）** | **約 84～88** | 上記の少量利用例。予算の目安として **80～90 USD/月**に丸める。 |

推論費はモデル名・バージョン・デプロイ種別で変わるため、一律の金額にはしていません。**月額総額 = 基盤費 ＋ 入力トークン数 ÷ 100 万 × 入力単価 ＋ 出力トークン数 ÷ 100 万 × 出力単価**で見積もります。キャッシュ入力などは対応する単価で分けて計算し、再送した会話履歴や課金対象の推論トークンも含めます。既存モデルの再利用でも追加の推論は無料になりません。PTU などの予約容量を利用する場合は、その契約費を別に計上してください。

**含めない費用・注意点**

- デプロイに使う SCM 到達用の端末・ランナー、VPN / ExpressRoute / Bastion / VM、モデル側の追加 Private Endpoint、リージョン間転送、サポート契約、税は含めません。必要な場合は別途加算します。
- 監査 API の本文ログ、大量の会話履歴・検索、Functions の無料枠超過や Always Ready の有効化で従量費が増えます。この金額は上限保証ではありません。
- Azure OpenAI 側の CMK は 2026-12-14 に追加しました。上記の 2026-12-12 時点の概算には、この追加に伴う Key Vault 操作やサービス管理リソースの費用を含めていないため、実際の構成・利用量で再見積もりしてください。
- **APIM Developer は開発・検証向けで SLA がありません。本番の最小構成・費用とは別です。** 本番候補の Standard v2、入口の非公開化、可用性対策などは[設計書](report/20261209-1519-azure-ai-gateway-architecture.md)に従い再見積もりします。
- 利用を止めるだけでは固定費はなくなりません。検証終了後は、保存データと Key Vault の保護設定を確認し、不要なパイロット用リソースを削除してください。共用の既存 Foundry と、その CMK に利用中の Vault・鍵・権限は削除対象に含めません。

料金の確認先：[Azure Retail Prices API](https://learn.microsoft.com/rest/api/cost-management/retail-prices/azure-retail-prices)、[APIM](https://azure.microsoft.com/en-us/pricing/details/api-management/)、[Private Link](https://azure.microsoft.com/en-us/pricing/details/private-link/)、[DNS](https://azure.microsoft.com/en-us/pricing/details/dns/)、[Functions](https://azure.microsoft.com/en-us/pricing/details/functions/)、[Cosmos DB](https://azure.microsoft.com/en-us/pricing/details/cosmos-db/serverless/)、[Azure Monitor](https://azure.microsoft.com/en-us/pricing/details/monitor/)、[Azure OpenAI](https://azure.microsoft.com/en-us/pricing/details/cognitive-services/openai-service/)。実際のリージョン・契約・通貨を指定して [Azure 料金計算ツール](https://azure.microsoft.com/en-us/pricing/calculator/)で確定してください。

## ローカル設定

Azure に接続するスクリプトは、PowerShell 7 と Azure CLI を使用します。[設計書](report/20261209-1519-azure-ai-gateway-architecture.md)で対象リソースと手順を確認し、`az login` で対象テナントにサインインしてください。`.env\env` を参照するスクリプトを実行する場合は、リポジトリのルートにそのファイルを作成し、以下の値を対象環境のものに置き換えてください。

```dotenv
SUBSCRIPTION_AZURE_ID=<Azure サブスクリプション ID>
TENANT_AZURE_ID=<Microsoft Entra テナント ID>
RESOURCE_GROUP_NAME=<リソースグループ名>
FOUNDRY_AZURE_ACCOUNT=<既存の Foundry アカウント名>
```

`.env` は Git の管理対象外です。移行元の環境ファイルや認証情報は含めていません。

## Azure 環境を再現する

新規リソースグループを対象に、[Bicep](infra/main.bicep) で APIM Developer（外部 VNet モード、システム割り当て ID）、Log Analytics、VNet・サブネット、Cosmos DB Serverless、Cosmos DB の Private Endpoint と Private DNS を作成します。Functions・Key Vault・Functions 用ストレージ、API ポリシー、診断、Workbook は後続のスクリプトで設定します。Bicep 単体では利用できる状態になりません。

パイロット用の構成です。APIM の入口はパブリック HTTPS で、Cosmos DB の公開アクセスとキー認証は無効です。作成したリソースには課金が発生します。

### 1. 前提を用意する

- PowerShell 7 と Azure CLI を用意し、`az bicep version` が失敗する場合は `az bicep install` を実行します。
- 同じサブスクリプションの**別リソースグループ**に、推論可能な Azure OpenAI Responses API のモデルデプロイを用意します。既存の Foundry とモデルを再利用し、新しく作成しません。モデル側で公開アクセスを無効にしている場合は、APIM から到達できる Private Endpoint と Private DNS を別途用意してください。
- Azure でリソース作成とロール割り当てが可能なアカウントを使用します。部署取得の設定には Microsoft Graph のアプリケーション権限を付与できる Entra 管理者、Functions のコード配布には **SCM の Private Endpoint に到達できる端末またはランナー**が必要です。

### 2. Bicep で基盤を作成する

例の値を置き換え、前述の `.env\env` にも同じサブスクリプション・テナント・リソースグループ・Foundry アカウントを設定します。コマンドはリポジトリのルートで実行します。

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$subscription = [guid]'<サブスクリプション ID>'
$tenant = '<Entra テナント ID>'
$rg = '<新規パイロット用リソースグループ名>'
$location = 'eastus2'
$publisherEmail = '<APIM の運用連絡先メール>'
$model = 'gpt-5.6-sol' # 既存のデプロイ名に合わせる

az login --tenant $tenant
az account set --subscription "$subscription"
az group create --name $rg --location $location --output none

# 既存スクリプトと同じ命名規則。
$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$subscription/$rg"))
$suffix = [Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant()
$apim = "apim-llm-audit-$suffix"
$workspace = "law-llm-audit-$suffix"
$deploymentArgs = @('--resource-group', $rg, '--template-file', '.\infra\main.bicep',
    '--parameters', "pilotSuffix=$suffix", "location=$location", "publisherEmail=$publisherEmail")
az deployment group validate @deploymentArgs
az deployment group create @deploymentArgs
```

### 3. Entra・APIM・Functions・Workbook を設定する

1. Entra のアプリ登録で、このパイロット用に `llm-memory-pilot-<suffix>` という名前の**単一テナント**アプリを用意します。API の公開でアプリケーション ID URI を `api://<アプリケーション ID>` とし、委任スコープ `Memory.Access` を追加します。v2 アクセストークン（`requestedAccessTokenVersion: 2`）を設定し、CLI で検証する場合は、承認済みクライアントに Microsoft Azure CLI（`04b07795-8ddb-461a-bbee-02f9e1bf7b46`）を追加してこのスコープを許可します。デプロイスクリプトは実行中のサインインユーザーだけを推論 API の許可リストに入れます。
2. 部署別上限を検証するユーザーの Entra ID の「ジョブ情報 → 部署」を設定します。APIM の ID に Microsoft Graph の `User.Read.All` を付与します。この権限はテナントのユーザープロファイルを読み取れるため、管理者の承認を得て実行してください。ポリシーによる取得は `department` のみに絞っています。
3. **SCM に到達可能な端末**で、下のコマンドを実行します。監査スクリプトは APIM の ID に既存 Foundry の推論ロールを付与し、専用監査 API と Azure Monitor のロガーを設定します。合成データによる送信・ログ到着まで確認するため、数分かかることがあります。監査 API は本文を Log Analytics に記録するため、検証には合成データだけを使用してください。

```powershell
$applicationId = '<手順1のアプリケーション（クライアント）ID>'
.\scripts\grant-apim-graph-user-read.ps1 -ResourceGroup $rg -ApimName $apim
.\scripts\configure-llm-audit-pilot.ps1 -Deployment $model
.\scripts\deploy-secure-memory.ps1 -ApplicationId $applicationId -Deployment $model
.\scripts\deploy-secure-ai-usage-workbook.ps1 -ResourceGroup $rg -ApimName $apim -WorkspaceName $workspace
```

Graph の権限を付与する管理者と API を使う検証ユーザーが異なる場合は、権限の付与後、`deploy-secure-memory.ps1` は検証ユーザーでサインインして実行します。そのユーザーにもスクリプトが行う Azure リソース作成・権限割り当てが許可されている必要があります。ZIP 配置段階で失敗し、それ以前のリソース構成が完了している場合は、接続を確認して `deploy-secure-memory.ps1` に `-Resume` を付けて再実行できます。

Cosmos DB に監査ログも同期保存する追加検証を行う場合に限り、[configure-cosmos-audit-pilot.ps1](scripts/configure-cosmos-audit-pilot.ps1) を `-ExpectedDeployment $model` 付きで実行します。これは監査 API のポリシーを書き換える別検証で、通常の構築では実行しません。

### Azure OpenAI 側の CMK を設定する

[configure-openai-cmk.ps1](scripts/configure-openai-cmk.ps1) は、設定済みの既存 Foundry リソースに CMK を適用します。**共用リソース全体への変更**であり、専用 Key Vault と鍵の追加料金が発生するため、対象を確認して実行してください。

```powershell
.\scripts\configure-openai-cmk.ps1 -ExpectedAccountName '<FOUNDRY_AZURE_ACCOUNT と同じリソース名>'
```

モデルと同じリージョンに Standard Key Vault `kv-aoai-<suffix>` と RSA-2048 鍵 `openai-cmk` を作成します。Vault は RBAC、論理削除、90 日の保持、消去保護を有効にし、公開アクセスを無効、ネットワークの既定動作を拒否として、信頼済み Microsoft サービスだけに例外を設けます。[信頼済みサービスの例外は公開アクセス無効でも有効](https://learn.microsoft.com/azure/key-vault/general/network-security#key-vault-firewall-enabled-trusted-services-only)です。Foundry のシステム割り当て ID に専用 Vault の `Key Vault Crypto Service Encryption User` を付与します。実行者には Vault・鍵の ARM 作成、ロール割り当て、Foundry の更新権限が必要です。既存の別 CMK は上書きしません。

**Responses API の `store=true` でサービス管理ストレージに保存される対象データは、Foundry 側の CMK で保護されます。** Functions の本文暗号化と自社 Cosmos DB の暗号化設定とは別です。既存の Functions 用 Vault は変更しません。CMK は保存時の暗号化であり、推論時の復号や Microsoft によるアクセスを技術的に不可能にするものではありません。鍵の更新時は Foundry 側の鍵バージョンも明示的に更新し、利用中の鍵・Vault・権限を削除しないでください。[公式の CMK 適用範囲](https://learn.microsoft.com/azure/foundry/concepts/customer-managed-keys#responses-api-service-managed-storage)を参照してください。

`/secure-openai/v1/responses` は `store` を省略すると `true` とし、Azure OpenAI と共通ストアの Cosmos DB の両方に履歴を保存します。明示的な `store=false` は OpenAI 側にも転送し、どちらにも会話履歴を保存しません。ユーザー別の履歴取得・検索・会話継続は従来どおり Functions／Cosmos DB で行います。OpenAI 側の保持・削除は共通ストアとは独立しており、Cosmos DB の保存失敗時でも OpenAI 側に履歴が残る場合があります。監査用の `/openai/v1/responses` は今回の変更対象外です。

### 4. 推論と利用ログを確認する

```powershell
$gateway = az apim show -g $rg -n $apim --query gatewayUrl -o tsv
$scope = "api://$applicationId/Memory.Access"
$token = az account get-access-token --scope $scope --query accessToken -o tsv
$body = @{ model = $model; input = 'Reply only with OK.'; store = $true } | ConvertTo-Json
try {
    Invoke-RestMethod -Uri "$gateway/secure-openai/v1/responses" -Method Post -Authentication Bearer `
        -Token (ConvertTo-SecureString $token -AsPlainText -Force) -ContentType 'application/json' -Body $body |
        Select-Object model, usage
} finally {
    Remove-Variable token
}
```

Azure Portal の **Azure Monitor → Workbooks → Secure Azure OpenAI Usage** で利用量を確認します。ログには取り込みの遅延があります。部署枠は検証用に月100トークンです。枠を使い切ると推論は `403` になるため、[標準 SDK の回帰テスト](scripts/test-secure-responses.py)を実行する場合は十分なトークン枠を設定してください。

## 参考：閉域前提の本番構成（既存の ER などを除く）

以下は、現行のパイロット機能を本番で提供するための**参考構成であり、未実装**です。社内ネットワークから Azure までの ExpressRoute（ER）・VPN、既存ハブネットワーク・Firewall・DNS 基盤などは用意済みとし、その構築・費用は対象外にします。

閉域化の対象は、**利用アプリから APIM への API 通信と、APIM・Functions からモデル・保存先へのデータ通信**です。Entra ID／Microsoft Graph への認証・部署照会、Azure の管理・監視に必要な通信まで、すべて Private Endpoint に置き換える意味ではありません。

| 対象 | 参考本番構成・パイロットからの変更 |
| --- | --- |
| APIM | **Standard v2、初期 1 ユニット**。入口に受信 Private Endpoint を設定して公開ネットワークアクセスを無効化し、バックエンドへの接続には**送信 VNet 統合**を使用。負荷試験で必要なユニット数を決定。 |
| APIM のサブネット | Standard v2 の送信 VNet 統合専用サブネットと NSG を用意し、`Microsoft.Web/serverFarms` に委任。現行 Developer の外部 VNet モードとは設定が異なる。 |
| Azure OpenAI | 既存の Responses API 対応モデルを再利用し、モデル側の Private Endpoint と Private DNS を設定。公開ネットワークアクセスとローカル認証（キー認証）を無効化し、通常の推論権限は APIM のマネージド ID に限定。 |
| Functions・保存先 | Functions Flex Consumption、Cosmos DB Serverless、Key Vault、Standard LRS Storage を初期候補として継続。既存の Private Endpoint 4 個を利用し、公開アクセスは無効のまま。**本番という理由だけで上位 SKU に変更しない**。 |
| Private Endpoint / DNS | APIM・Azure OpenAI を加えて**合計 6 個の Private Endpoint と 6 個の Private DNS ゾーン**が基本。モデル側が既設なら再利用。社内 DNS から APIM を、Azure 内から各バックエンドをプライベート IP で名前解決できるよう既存 DNS と連携。 |
| 認証・利用制限 | Entra ID 認証と Graph の部署照会を継続。パイロットの検証ユーザー限定許可リストを本番用の許可対象に変更し、個人・部署別トークン上限を業務に合わせて設定。 |
| 監視・運用 | Log Analytics と Workbook を継続し、エラー率・遅延・利用上限・費用のアラートを設定。会話の保持期間、復旧目標とバックアップ／復旧手順、権限の棚卸しを決定。Functions の SCM に到達できる既存の端末または CI/CD ランナーを使用。 |

### 参考費用と適用範囲

上記の最小パイロットと同じ **East US 2・730 時間/月・税別・2026-12-12 確認の公開 USD 単価**で、少量利用時は次の目安です。既存の共用リソースも含めた構成全体の概算であり、すべてが新規追加費用になるわけではありません。

| 費目 | 概算 USD/月 | 前提 |
| --- | ---: | --- |
| APIM Standard v2 | 約 700.00 | 0.9589 USD/時 × 730 時間 × 1 ユニット。API リクエストはプランの包含枠内。 |
| Private Endpoint | 43.80 | 0.01 USD/時 × 730 時間 × 合計 6 個。 |
| Private DNS ゾーン | 3.00 | 0.50 USD/ゾーン月 × 合計 6 個。 |
| その他の基盤従量費 | 数～十数 USD | 前述の少量利用例と同程度の Functions・Cosmos DB・ログ・Storage・Key Vault・DNS クエリ・通信など。 |
| **基盤の予算目安** | **約 750～770** | **約 112,500～115,500 円/月（1 USD = 150 円）＋ モデル推論費**。ER などの既存基盤費は含まない。 |

この概算は高可用性・災害対策まで保証する構成ではありません。可用性・復旧要件に応じた APIM の追加ユニットや上位 SKU、データの冗長化、Functions のコールドスタート対策としての Always Ready などは別途判断・加算します。監視通信も Private Link に限定する要件がある場合は、Azure Monitor Private Link Scope などの対応範囲・接続方式を別途設計します。

**現行の Bicep と構築スクリプトは Developer の外部 VNet モードを前提としており、SKU 名の変更だけではこの本番構成になりません。** 本番化にはネットワーク設定と前提チェックの変更、データ・API 設定の移行、疎通・権限・負荷・復旧の検証が必要です。接続方式の根拠は [APIM の VNet 構成](https://learn.microsoft.com/azure/api-management/virtual-network-concepts)と [Standard v2 の送信 VNet 統合要件](https://learn.microsoft.com/azure/api-management/integrate-vnet-outbound)を参照してください。
