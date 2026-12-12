#requires -Version 7.0
param(
    [Parameter(Mandatory)]
    [guid]$ApplicationId,
    [ValidatePattern('^[a-zA-Z0-9._-]+$')]
    [string]$Deployment = 'gpt-5.6-sol',
    [switch]$Resume,
    [switch]$PackageAlreadyDeployed
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($PackageAlreadyDeployed -and -not $Resume) { throw '-PackageAlreadyDeployed requires -Resume.' }
$config = @{}
Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.env\env') | ForEach-Object {
    if ($_ -match '^\s*(?:export\s+|\$env:)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
        $config[$Matches[1]] = $Matches[2].Trim().Trim([char]34, [char]39)
    }
}
$subscription = [guid]::Parse($config.SUBSCRIPTION_AZURE_ID)
$tenant = [guid]::Parse($config.TENANT_AZURE_ID)
$rg = $config.RESOURCE_GROUP_NAME
if (-not $rg -or -not $config.FOUNDRY_AZURE_ACCOUNT) { throw 'Pilot configuration is incomplete.' }
$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$subscription/$rg"))
$suffix = [Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant()
$base = @('--subscription', "$subscription", '--resource-group', $rg, '--only-show-errors')
$cosmosName = "cosmos-llm-audit-$suffix"
$functionName = "func-secure-memory-$suffix"
$storageName = "stsm$suffix"
$vaultName = "kv-sm-$suffix"
$apim = az apim show @base -n "apim-llm-audit-$suffix" -o json | ConvertFrom-Json
$cosmos = az cosmosdb show @base -n $cosmosName -o json | ConvertFrom-Json
$vnet = az network vnet show @base -n vnet-llm-audit -o json | ConvertFrom-Json
$privateSubnet = "$($vnet.id)/subnets/private-endpoints"
$functionSubnet = "$($vnet.id)/subnets/secure-memory-functions"
if ($cosmos.publicNetworkAccess -ne 'Disabled' -or -not $cosmos.disableLocalAuth -or $apim.virtualNetworkType -ne 'External') {
    throw 'The existing private-network pilot prerequisites were not met.'
}
$app = az ad app show --id "$ApplicationId" --only-show-errors -o json | ConvertFrom-Json
if ($app.displayName -ne "llm-memory-pilot-$suffix" -or $app.signInAudience -ne 'AzureADMyOrg') {
    throw 'Expected the existing single-tenant Memory.Access API registration.'
}
$pilotUser = [guid]::Parse((az ad signed-in-user show --only-show-errors --query id -o tsv))
$foundry = @(az cognitiveservices account list --subscription "$subscription" --only-show-errors -o json |
    ConvertFrom-Json | Where-Object name -eq $config.FOUNDRY_AZURE_ACCOUNT)
if ($foundry.Count -ne 1) { throw 'The existing Foundry account was not uniquely identified.' }
$endpoint = [uri]$foundry[0].properties.endpoints.'OpenAI Language Model Instance API'
if ($endpoint.Scheme -ne 'https' -or $endpoint.Host -notmatch '^[a-z0-9-]+\.openai\.azure\.com$' -or
    -not $endpoint.IsDefaultPort -or $endpoint.UserInfo) { throw 'Unexpected Azure OpenAI endpoint.' }
$modelState = az cognitiveservices account deployment show --subscription "$subscription" -g $foundry[0].resourceGroup `
    -n $foundry[0].name --deployment-name $Deployment --query properties.provisioningState --only-show-errors -o tsv
if ($modelState -ne 'Succeeded') { throw 'The existing Foundry deployment is not ready.' }

$armToken = az account get-access-token --subscription "$subscription" --resource https://management.azure.com/ `
    --query accessToken --only-show-errors -o tsv
function Invoke-Arm($Method, $Id, $Version, $Body) {
    $args = @{
        Method = $Method; Uri = "https://management.azure.com${Id}?api-version=$Version"
        Headers = @{ Authorization = "Bearer $armToken" }; TimeoutSec = 90
    }
    if ($null -ne $Body) { $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 20 -Compress }
    Invoke-RestMethod @args
}
function Set-Apim($Id, $Properties) {
    Invoke-Arm Put "$($apim.id)/$Id" '2024-05-01' @{ properties = $Properties } | Out-Null
}
function Connect-PrivateEndpoint($Name, $ResourceId, $Group, $Zone) {
    az network private-dns zone create @base -n $Zone -o none
    az network private-dns link vnet create @base -z $Zone -n secure-memory-vnet -v $vnet.id -e false -o none
    az network private-endpoint create @base -n $Name --subnet $privateSubnet --location $vnet.location `
        --private-connection-resource-id $ResourceId --group-id $Group --connection-name $Name -o none
    $zoneId = az network private-dns zone show @base -n $Zone --query id -o tsv
    az network private-endpoint dns-zone-group create @base --endpoint-name $Name -n default `
        --private-dns-zone $zoneId --zone-name $Group -o none
}

Write-Host 'Provisioning the isolated secure memory backend.'
if (-not $Resume) {
    $functionNetwork = $vnet.subnets | Where-Object name -eq 'secure-memory-functions'
    if (-not $functionNetwork) {
        az network vnet subnet create @base --vnet-name $vnet.name -n secure-memory-functions --address-prefixes 10.77.0.96/27 `
            --delegations Microsoft.App/environments -o none
    } elseif ($functionNetwork.addressPrefix -ne '10.77.0.96/27' -or
        'Microsoft.App/environments' -notin $functionNetwork.delegations.serviceName) {
        throw 'The existing secure-memory-functions subnet does not match the required address range and delegation.'
    }
    az cosmosdb sql container create @base --account-name $cosmosName -d llm-audit -n secure-conversations `
        --partition-key-path /owner --ttl 2592000 -o none
    az keyvault create @base -n $vaultName -l $vnet.location --enable-rbac-authorization true `
        --enable-purge-protection true --public-network-access Disabled -o none
}
$vault = az keyvault show @base -n $vaultName -o json | ConvertFrom-Json
if (-not $Resume) { Connect-PrivateEndpoint 'pe-secure-memory-vault' $vault.id 'vault' 'privatelink.vaultcore.azure.net' }
$keyResource = "$($vault.id)/keys/conversation-kek"
$existingKey = Invoke-WebRequest "https://management.azure.com${keyResource}?api-version=2023-07-01" `
    -Headers @{ Authorization = "Bearer $armToken" } -SkipHttpErrorCheck -TimeoutSec 30
$key = if ($existingKey.StatusCode -eq 200) { $existingKey.Content | ConvertFrom-Json } elseif ($existingKey.StatusCode -eq 404) {
    Invoke-Arm Put $keyResource '2023-07-01' @{ properties = @{
        kty = 'RSA'; keySize = 3072; keyOps = @('wrapKey', 'unwrapKey'); attributes = @{ enabled = $true }
    } }
} else { throw "Key Vault key lookup returned HTTP $($existingKey.StatusCode)." }
$keyId = $key.properties.keyUriWithVersion
if (-not $keyId) { throw 'Key Vault did not return a versioned key URI.' }

if (-not $Resume) {
    az storage account create @base -n $storageName -l $vnet.location --sku Standard_LRS --kind StorageV2 `
        --allow-blob-public-access false --min-tls-version TLS1_2 -o none
}
$storageId = az storage account show @base -n $storageName --query id -o tsv
if (-not $Resume) {
    Connect-PrivateEndpoint 'pe-secure-memory-storage' $storageId 'blob' 'privatelink.blob.core.windows.net'
    az functionapp create @base -n $functionName --storage-account $storageName --flexconsumption-location $vnet.location `
        --runtime python --runtime-version 3.12 --functions-version 4 --vnet $vnet.id --subnet $functionSubnet `
        --assign-identity '[system]' --https-only true -o none
}
$function = az functionapp show @base -n $functionName -o json | ConvertFrom-Json
$principalId = $function.identity.principalId
if (-not $principalId) { throw 'The Function managed identity is missing.' }
$functionHost = (Invoke-Arm Get $function.id '2024-11-01').properties.defaultHostName
if ($functionHost -notmatch '^[a-z0-9-]+\.azurewebsites\.net$') { throw 'Unexpected Function hostname.' }
if (-not $Resume) {
    az role assignment create --subscription "$subscription" --scope $keyResource --assignee-object-id $principalId `
        --assignee-principal-type ServicePrincipal --role 'Key Vault Crypto Service Encryption User' --only-show-errors -o none
    az cosmosdb sql role assignment create @base --account-name $cosmosName --principal-id $principalId `
        --role-definition-id '00000000-0000-0000-0000-000000000002' --role-assignment-id '40119da6-f031-49b0-aa22-ded55a5727a3' `
        --scope '/dbs/llm-audit/colls/secure-conversations' -o none
    Connect-PrivateEndpoint 'pe-secure-memory-function' $function.id 'sites' 'privatelink.azurewebsites.net'
}
Invoke-Arm Patch $function.id '2024-11-01' @{ properties = @{ publicNetworkAccess = 'Disabled' } } | Out-Null
az storage account update @base -n $storageName --public-network-access Disabled -o none
az role assignment create --subscription "$subscription" --scope $storageId --assignee-object-id $principalId `
    --assignee-principal-type ServicePrincipal --role 'Storage Blob Data Owner' --only-show-errors -o none
az functionapp deployment config set @base -n $functionName --deployment-storage-auth-type SystemAssignedIdentity -o none

Write-Host 'Configuring the new APIM routes without changing the existing audit route.'
$backend = $endpoint.GetLeftPart([System.UriPartial]::Authority)
$settings = @{
    COSMOS_ENDPOINT = $cosmos.documentEndpoint
    MEMORY_KEY_ID = $keyId
    MEMORY_MODEL = $Deployment
}
$settingsResource = "$($function.id)/config/appsettings"
$appSettings = (Invoke-Arm Post "$settingsResource/list" '2024-11-01').properties
$appSettings.PSObject.Properties.Remove('AzureWebJobsStorage')
$appSettings.PSObject.Properties.Remove('DEPLOYMENT_STORAGE_CONNECTION_STRING')
$appSettings.PSObject.Properties.Remove('MEMORY_INFERENCE_URL')
$appSettings.PSObject.Properties.Remove('MEMORY_INFERENCE_KEY')
$appSettings | Add-Member -NotePropertyName 'AzureWebJobsStorage__accountName' -NotePropertyValue $storageName -Force
foreach ($keyName in $settings.Keys) { $appSettings | Add-Member -NotePropertyName $keyName -NotePropertyValue $settings[$keyName] -Force }
Invoke-Arm Put $settingsResource '2024-11-01' @{ properties = $appSettings } | Out-Null

if (-not $PackageAlreadyDeployed) {
    $package = Join-Path ([System.IO.Path]::GetTempPath()) "secure-memory-$([guid]::NewGuid().ToString('N')).zip"
    try {
        $src = Join-Path $PSScriptRoot 'secure-memory-function'
        Compress-Archive -LiteralPath @((Join-Path $src 'host.json'), (Join-Path $src 'function_app.py'), (Join-Path $src 'requirements.txt')) `
            -DestinationPath $package
        az functionapp deployment source config-zip @base -n $functionName --src $package --build-remote true -o none
    } finally {
        if (Test-Path -LiteralPath $package) { Remove-Item -LiteralPath $package }
    }
}
$functionKey = az functionapp keys list @base -n $functionName --query functionKeys.default -o tsv
if (-not $functionKey) { throw 'The Function invocation key is missing.' }
Set-Apim 'namedValues/secure-memory-function-key' @{ displayName = 'secure-memory-function-key'; value = $functionKey; secret = $true }
$functionHeaders = @"
      <set-header name="x-memory-tenant" exists-action="override"><value>$tenant</value></set-header>
      <set-header name="x-memory-user" exists-action="override"><value>@(((Jwt)context.Variables["secure-memory-jwt"]).Claims.GetValueOrDefault("oid", ""))</value></set-header>
      <set-header name="x-memory-app" exists-action="override"><value>@(((Jwt)context.Variables["secure-memory-jwt"]).Claims.GetValueOrDefault("azp", ""))</value></set-header>
      <set-header name="x-functions-key" exists-action="override"><value>{{secure-memory-function-key}}</value></set-header>
      <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
"@
$validateCaller = @"
    <validate-azure-ad-token tenant-id="$tenant" output-token-variable-name="secure-memory-jwt">
      <audiences><audience>$ApplicationId</audience></audiences>
      <required-claims>
        <claim name="scp" match="any" separator=" "><value>Memory.Access</value></claim>
        <claim name="oid"><value>$pilotUser</value></claim>
      </required-claims>
    </validate-azure-ad-token>
"@
$quotaPolicy = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'secure-responses-quota.xml') -Raw).Trim()
[void][xml]$quotaPolicy
$quotaSteps = $quotaPolicy.Substring('<quota-policies>'.Length, $quotaPolicy.Length - '<quota-policies></quota-policies>'.Length).Trim()
$memoryPolicy = @"
<policies>
  <inbound>
    <base />
$validateCaller
$quotaSteps
    <set-variable name="secure-traceparent" value='@(context.Request.Headers.GetValueOrDefault("traceparent", "-"))' />
    <send-request mode="new" response-variable-name="prepared" timeout="30" ignore-error="true">
      <set-url>https://$functionHost/api/responses/prepare</set-url>
      <set-method>POST</set-method>
$functionHeaders
      <set-header name="x-memory-traceparent" exists-action="override"><value>@((string)context.Variables["secure-traceparent"])</value></set-header>
      <set-body>@(context.Request.Body.As&lt;string&gt;())</set-body>
    </send-request>
    <choose>
      <when condition='@(context.Variables.GetValueOrDefault&lt;IResponse&gt;("prepared") == null)'>
        <return-response>
          <set-status code="503" reason="Secure memory unavailable" />
          <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
          <set-body>{"error":{"code":"secure_memory_unavailable","message":"Secure memory is unavailable."}}</set-body>
        </return-response>
      </when>
      <when condition='@(((IResponse)context.Variables["prepared"]).StatusCode != 200)'>
        <return-response response-variable-name="prepared" />
      </when>
    </choose>
    <set-variable name="secure-prepared" value='@(((IResponse)context.Variables["prepared"]).Body.As&lt;string&gt;())' />
    <set-body>@(JObject.Parse((string)context.Variables["secure-prepared"])["backend"].ToString())</set-body>
    <rewrite-uri template="/openai/v1/responses" copy-unmatched-params="false" />
    <set-backend-service base-url="$backend" />
    <set-header name="api-key" exists-action="delete" />
    <set-header name="Ocp-Apim-Subscription-Key" exists-action="delete" />
    <set-header name="x-functions-key" exists-action="delete" />
    <set-header name="x-memory-tenant" exists-action="delete" />
    <set-header name="x-memory-user" exists-action="delete" />
    <set-header name="x-memory-app" exists-action="delete" />
    <set-header name="x-memory-traceparent" exists-action="delete" />
    <authentication-managed-identity resource="https://cognitiveservices.azure.com" />
  </inbound>
  <backend><base /></backend>
  <outbound>
    <base />
    <choose>
      <when condition='@(context.Response.StatusCode == 200)'>
        <trace source="secure-ai-usage" severity="information">
          <message>@{
              var result = context.Response.Body.As&lt;JObject&gt;(preserveContent: true);
              var caller = (Jwt)context.Variables["secure-memory-jwt"];
              var usage = result["usage"] as JObject;
              return new JObject {
                  ["schema"] = "secure-ai-usage-v1",
                  ["requestId"] = context.RequestId.ToString(),
                  ["tenantId"] = caller.Claims.GetValueOrDefault("tid", ""),
                  ["userId"] = caller.Claims.GetValueOrDefault("oid", ""),
                  ["appId"] = caller.Claims.GetValueOrDefault("azp", ""),
                  ["model"] = result["model"],
                  ["inputTokens"] = usage?["input_tokens"],
                  ["outputTokens"] = usage?["output_tokens"]
              }.ToString(Newtonsoft.Json.Formatting.None);
          }</message>
        </trace>
        <choose>
          <when condition='@((bool)JObject.Parse((string)context.Variables["secure-prepared"])["store"])'>
            <send-request mode="new" response-variable-name="committed" timeout="30" ignore-error="true">
              <set-url>https://$functionHost/api/responses/commit</set-url>
              <set-method>POST</set-method>
$functionHeaders
              <set-header name="x-memory-traceparent" exists-action="override"><value>@((string)context.Variables["secure-traceparent"])</value></set-header>
              <set-body>@{
                  var prepared = JObject.Parse((string)context.Variables["secure-prepared"]);
                  return new JObject {
                      ["input"] = prepared["backend"]["input"],
                      ["traceEtag"] = prepared["traceEtag"],
                      ["response"] = context.Response.Body.As&lt;JObject&gt;(preserveContent: true)
                  }.ToString();
              }</set-body>
            </send-request>
            <choose>
              <when condition='@(context.Variables.GetValueOrDefault&lt;IResponse&gt;("committed")?.StatusCode == 409)'>
                <return-response response-variable-name="committed" />
              </when>
              <when condition='@(context.Variables.GetValueOrDefault&lt;IResponse&gt;("committed")?.StatusCode != 201)'>
                <return-response>
                  <set-status code="503" reason="Secure memory unavailable" />
                  <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                  <set-body>{"error":{"code":"secure_memory_unavailable","message":"The response could not be saved."}}</set-body>
                </return-response>
              </when>
            </choose>
          </when>
        </choose>
        <set-body>@{
            var prepared = JObject.Parse((string)context.Variables["secure-prepared"]);
            var result = context.Response.Body.As&lt;JObject&gt;();
            result["previous_response_id"] = prepared["previous_response_id"];
            result["store"] = prepared["store"];
            return result.ToString();
        }</set-body>
        <set-header name="Cache-Control" exists-action="override"><value>no-store</value></set-header>
      </when>
    </choose>
  </outbound>
  <on-error><base /></on-error>
</policies>
"@
[void][xml]$memoryPolicy
$responsesApi = 'apis/secure-responses'
Set-Apim $responsesApi @{
    displayName = 'Secure Azure OpenAI Responses'; path = 'secure-openai/v1'; serviceUrl = $backend
    protocols = @('https'); subscriptionRequired = $false
}
Set-Apim "$responsesApi/operations/responses" @{ displayName = 'Create response'; method = 'POST'; urlTemplate = '/responses' }
Set-Apim "$responsesApi/policies/policy" @{ format = 'rawxml'; value = $memoryPolicy }
Set-Apim "$responsesApi/diagnostics/azuremonitor" @{
    loggerId = "$($apim.id)/loggers/azuremonitor"
    verbosity = 'information'
    sampling = @{ samplingType = 'fixed'; percentage = 100 }
}
$historyOperation = "$responsesApi/operations/response-history"
$historyPolicy = @"
<policies>
  <inbound>
$validateCaller
    <choose>
      <when condition='@{
          var id = context.Request.MatchedParameters["responseId"];
          return id.Length == 0 || Regex.Match(id, "^(?:resp_[A-Za-z0-9_-]{1,250}|saved_[0-9a-f]{32})").Length != id.Length;
      }'>
        <return-response>
          <set-status code="400" reason="Invalid response ID" />
          <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
          <set-body>{"error":{"code":"invalid_response_id"}}</set-body>
        </return-response>
      </when>
    </choose>
    <send-request mode="new" response-variable-name="history" timeout="30" ignore-error="true">
      <set-url>@("https://$functionHost/api/responses/" + Uri.EscapeDataString(context.Request.MatchedParameters["responseId"]) + "/history")</set-url>
      <set-method>GET</set-method>
$functionHeaders
    </send-request>
    <choose>
      <when condition='@(context.Variables.GetValueOrDefault&lt;IResponse&gt;("history") == null)'>
        <return-response>
          <set-status code="503" reason="Secure memory unavailable" />
          <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
          <set-header name="Cache-Control" exists-action="override"><value>no-store</value></set-header>
          <set-body>{"error":{"code":"secure_memory_unavailable"}}</set-body>
        </return-response>
      </when>
    </choose>
    <return-response response-variable-name="history" />
  </inbound>
  <backend><base /></backend>
  <outbound><base /></outbound>
  <on-error><base /></on-error>
</policies>
"@
[void][xml]$historyPolicy
Set-Apim $historyOperation @{
    displayName = 'Read saved response history'; method = 'GET'; urlTemplate = '/responses/{responseId}/history'
    templateParameters = @(@{ name = 'responseId'; type = 'string'; required = $true })
}
Set-Apim "$historyOperation/policies/policy" @{ format = 'rawxml'; value = $historyPolicy }
$searchOperation = "$responsesApi/operations/search-history"
$searchPolicy = @"
<policies>
  <inbound>
$validateCaller
    <send-request mode="new" response-variable-name="search" timeout="30" ignore-error="true">
      <set-url>https://$functionHost/api/history/search</set-url>
      <set-method>POST</set-method>
$functionHeaders
      <set-body>@(context.Request.Body.As&lt;string&gt;())</set-body>
    </send-request>
    <choose>
      <when condition='@(context.Variables.GetValueOrDefault&lt;IResponse&gt;("search") == null)'>
        <return-response>
          <set-status code="503" reason="Secure memory unavailable" />
          <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
          <set-body>{"error":{"code":"secure_memory_unavailable"}}</set-body>
        </return-response>
      </when>
    </choose>
    <return-response response-variable-name="search" />
  </inbound>
  <backend><base /></backend>
  <outbound><base /></outbound>
  <on-error><base /></on-error>
</policies>
"@
[void][xml]$searchPolicy
Set-Apim $searchOperation @{ displayName = 'Search saved history'; method = 'POST'; urlTemplate = '/history/search' }
Set-Apim "$searchOperation/policies/policy" @{ format = 'rawxml'; value = $searchPolicy }

Write-Host "Secure Responses gateway: $($apim.gatewayUrl.TrimEnd('/'))/secure-openai/v1"
