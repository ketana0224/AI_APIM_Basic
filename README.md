# AI_APIM_Basic

Azure API Management と Azure OpenAI Responses API を使った共通 AI API 基盤のパイロットです。構成、検証結果、実行手順は[アーキテクチャ設計書](report/20261209-1519-azure-ai-gateway-architecture.md)を参照してください。実装・検証用ファイルは [scripts](scripts/) にあります。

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

### 4. 推論と利用ログを確認する

```powershell
$gateway = az apim show -g $rg -n $apim --query gatewayUrl -o tsv
$scope = "api://$applicationId/Memory.Access"
$token = az account get-access-token --scope $scope --query accessToken -o tsv
$body = @{ model = $model; input = 'Reply only with OK.'; store = $false } | ConvertTo-Json
try {
    Invoke-RestMethod -Uri "$gateway/secure-openai/v1/responses" -Method Post -Authentication Bearer `
        -Token (ConvertTo-SecureString $token -AsPlainText -Force) -ContentType 'application/json' -Body $body |
        Select-Object model, usage
} finally {
    Remove-Variable token
}
```

Azure Portal の **Azure Monitor → Workbooks → Secure Azure OpenAI Usage** で利用量を確認します。ログには取り込みの遅延があります。部署枠は検証用に月100トークンです。枠を使い切ると推論は `403` になるため、[標準 SDK の回帰テスト](scripts/test-secure-responses.py)を実行する場合は十分なトークン枠を設定してください。
