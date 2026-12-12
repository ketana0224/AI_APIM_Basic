#requires -Version 7.0
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-zA-Z0-9._-]+$')]
    [string]$Deployment,

    [ValidateRange(1, 60)]
    [int]$LogWaitMinutes = 15
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$config = @{}
Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.env\env') | ForEach-Object {
    if ($_ -match '^\s*(?:export\s+|\$env:)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
        $config[$Matches[1]] = $Matches[2].Trim().Trim([char]34, [char]39)
    }
}
foreach ($key in 'SUBSCRIPTION_AZURE_ID', 'TENANT_AZURE_ID', 'RESOURCE_GROUP_NAME', 'FOUNDRY_AZURE_ACCOUNT') {
    if ([string]::IsNullOrWhiteSpace($config[$key])) {
        throw "Missing configuration key: $key"
    }
}

$subscription = $config.SUBSCRIPTION_AZURE_ID
$resourceGroup = $config.RESOURCE_GROUP_NAME
$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$subscription/$resourceGroup"))
$suffix = [Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant()
$apimName = "apim-llm-audit-$suffix"
$workspaceName = "law-llm-audit-$suffix"

$foundry = @(az cognitiveservices account list --subscription $subscription --only-show-errors --output json |
    ConvertFrom-Json | Where-Object name -eq $config.FOUNDRY_AZURE_ACCOUNT)
if ($foundry.Count -ne 1 -or $foundry[0].resourceGroup -eq $resourceGroup) {
    throw 'The existing Foundry account must resolve uniquely and be outside the pilot resource group.'
}
$foundry = $foundry[0]
$model = @(az cognitiveservices account deployment list --subscription $subscription --resource-group $foundry.resourceGroup --name $foundry.name --only-show-errors --output json |
    ConvertFrom-Json | Where-Object { $_.name -ceq $Deployment -and $_.properties.provisioningState -eq 'Succeeded' })
if ($model.Count -ne 1) {
    throw 'The selected deployment is not ready in the existing Foundry account.'
}
$openAiEndpoint = [uri]$foundry.properties.endpoints.'OpenAI Language Model Instance API'
if ($openAiEndpoint.Scheme -ne 'https' -or -not $openAiEndpoint.IsDefaultPort -or
    $openAiEndpoint.UserInfo -or $openAiEndpoint.Host -notmatch '^[a-z0-9][a-z0-9-]*\.openai\.azure\.com$') {
    throw 'Foundry did not return the expected HTTPS Azure OpenAI resource endpoint.'
}
$backend = $openAiEndpoint.GetLeftPart([System.UriPartial]::Authority)

$workspace = az monitor log-analytics workspace show --subscription $subscription --resource-group $resourceGroup --workspace-name $workspaceName --only-show-errors --output json | ConvertFrom-Json
$apim = az apim show --subscription $subscription --resource-group $resourceGroup --name $apimName --only-show-errors --output json | ConvertFrom-Json
if ($apim.provisioningState -ne 'Succeeded' -or -not $apim.identity.principalId) {
    throw 'APIM provisioning and its system-assigned identity must be ready.'
}

$principal = $apim.identity.principalId
$role = 'Cognitive Services OpenAI User'
$assignments = az role assignment list --subscription $subscription --scope $foundry.id --role $role --only-show-errors --output json | ConvertFrom-Json
if (-not ($assignments | Where-Object { $_.principalId -eq $principal -and $_.scope -eq $foundry.id })) {
    az role assignment create --subscription $subscription --scope $foundry.id --assignee-object-id $principal --assignee-principal-type ServicePrincipal --role $role --only-show-errors --output none
}

function Get-AzureToken([string]$Resource) {
    az account get-access-token --subscription $subscription --resource $Resource --query accessToken --output tsv --only-show-errors
}

$armHeaders = @{ Authorization = "Bearer $(Get-AzureToken 'https://management.azure.com/')" }
function Invoke-Arm([string]$Method, [string]$Id, [string]$Version, [hashtable]$Properties) {
    $args = @{
        Method = $Method
        Uri = "https://management.azure.com${Id}?api-version=$Version"
        Headers = $armHeaders
        TimeoutSec = 60
    }
    if ($Properties) {
        $args.ContentType = 'application/json'
        $args.Body = @{ properties = $Properties } | ConvertTo-Json -Depth 20 -Compress
    }
    Invoke-RestMethod @args
}

$apiId = "$($apim.id)/apis/responses-audit"
$apiVersion = '2024-05-01'
$diagnosticVersion = '2025-09-01-preview'
$loggerId = "$($apim.id)/loggers/azuremonitor"

Invoke-Arm Put "$($apim.id)/providers/Microsoft.Insights/diagnosticSettings/llm-audit" '2021-05-01-preview' @{
    workspaceId = $workspace.id
    logAnalyticsDestinationType = 'Dedicated'
    logs = @(
        @{ category = 'GatewayLlmLogs'; enabled = $true }
        @{ category = 'GatewayLogs'; enabled = $true }
    )
} | Out-Null
Invoke-Arm Put $loggerId $apiVersion @{
    loggerType = 'azureMonitor'; resourceId = $workspace.id; isBuffered = $true
} | Out-Null
Invoke-Arm Put $apiId $apiVersion @{
    displayName = 'Responses audit pilot'
    path = 'openai/v1'
    serviceUrl = $backend
    protocols = @('https')
    subscriptionRequired = $true
} | Out-Null
Invoke-Arm Put "$apiId/operations/responses-create" $apiVersion @{
    displayName = 'Create response'; method = 'POST'; urlTemplate = '/responses'
    request = @{ representations = @(@{ contentType = 'application/json' }) }
} | Out-Null

$policy = @"
<policies>
    <inbound>
        <base />
        <rewrite-uri template="/openai/v1/responses" copy-unmatched-params="false" />
        <set-body>@{
            var payload = context.Request.Body.As&lt;JObject&gt;();
            payload["model"] = "$Deployment";
            payload["store"] = false;
            payload["stream"] = false;
            return payload.ToString();
        }</set-body>
        <set-header name="api-key" exists-action="delete" />
        <set-header name="Ocp-Apim-Subscription-Key" exists-action="delete" />
        <authentication-managed-identity resource="https://cognitiveservices.azure.com" ignore-error="false" />
    </inbound>
    <backend><base /></backend>
    <outbound><base /></outbound>
    <on-error><base /></on-error>
</policies>
"@
[void][xml]$policy
Invoke-Arm Put "$apiId/policies/policy" $apiVersion @{ format = 'rawxml'; value = $policy } | Out-Null
Invoke-Arm Put "$apiId/diagnostics/azuremonitor" $diagnosticVersion @{
    loggerId = $loggerId
    sampling = @{ samplingType = 'fixed'; percentage = 100 }
    largeLanguageModel = @{
        logs = 'enabled'
        requests = @{ messages = 'all'; maxSizeInBytes = 262144 }
        responses = @{ messages = 'all'; maxSizeInBytes = 262144 }
    }
} | Out-Null
$diagnostic = Invoke-Arm Get "$apiId/diagnostics/azuremonitor" $diagnosticVersion
if ($diagnostic.properties.sampling.percentage -ne 100 -or
    $diagnostic.properties.largeLanguageModel.logs -ne 'enabled' -or
    $diagnostic.properties.largeLanguageModel.requests.maxSizeInBytes -ne 262144 -or
    $diagnostic.properties.largeLanguageModel.responses.maxSizeInBytes -ne 262144) {
    throw 'The provisioned API diagnostic does not have the requested LLM logging settings.'
}

$smokeSubscription = "$($apim.id)/subscriptions/audit-smoke"
Invoke-Arm Put $smokeSubscription $apiVersion @{ displayName = 'Audit smoke test'; scope = $apiId; state = 'active' } | Out-Null
$key = (Invoke-Arm Post "$smokeSubscription/listSecrets" $apiVersion).primaryKey
if (-not $key) {
    throw 'The API-scoped smoke-test subscription key was not available.'
}

$marker = "audit-$([guid]::NewGuid().ToString('N'))"
$inputText = "Output exactly $marker and nothing else."
$gatewayUrl = "$($apim.gatewayUrl.TrimEnd('/'))/openai/v1/responses"
$payload = @{ input = $inputText; stream = $false } | ConvertTo-Json -Compress
$startedAt = [DateTime]::UtcNow
for ($attempt = 1; $attempt -le 12; $attempt++) {
    $response = Invoke-RestMethod -Uri $gatewayUrl -Method Post -ContentType 'application/json' -Headers @{
        'Ocp-Apim-Subscription-Key' = $key
    } -Body $payload -SkipHttpErrorCheck -StatusCodeVariable httpStatus -TimeoutSec 90
    if ($httpStatus -eq 200) { break }
    if ($httpStatus -notin 401, 403, 404) { throw "APIM Responses returned HTTP $httpStatus." }
    if ($attempt -lt 12) { Start-Sleep -Seconds 15 }
}
if ($httpStatus -ne 200) { throw "APIM Responses returned HTTP $httpStatus after allowing for configuration and RBAC propagation." }
$outputText = @($response.output | Where-Object type -eq 'message' |
    ForEach-Object { $_.content } | Where-Object type -eq 'output_text' | ForEach-Object { $_.text }) -join ''
if ($response.status -ne 'completed' -or $outputText.Trim() -ne $marker) {
    throw 'Azure OpenAI did not return the expected completed synthetic response through APIM.'
}
Write-Output 'Responses inference passed: HTTP 200 and expected synthetic output.'

$logHeaders = @{ Authorization = "Bearer $(Get-AzureToken 'https://api.loganalytics.io')" }
$logQuery = @"
union isfuzzy=true ApiManagementGatewayLlmLog, (datatable(TimeGenerated:datetime, CorrelationId:string, RequestMessages:dynamic, ResponseMessages:dynamic)[])
| where TimeGenerated >= datetime($($startedAt.ToString('o')))
| extend InputMatch = tostring(RequestMessages) contains "$inputText",
         OutputMatch = tostring(ResponseMessages) contains "$marker"
| summarize InputMatches=countif(InputMatch), OutputMatches=countif(OutputMatch) by CorrelationId
| where isnotempty(CorrelationId) and InputMatches > 0 and OutputMatches > 0
| project CorrelationId, InputMatches, OutputMatches
"@
$logUrl = "https://api.loganalytics.azure.com/v1/workspaces/$($workspace.customerId)/query"
$deadline = [DateTime]::UtcNow.AddMinutes($LogWaitMinutes)
do {
    $logs = Invoke-RestMethod -Method Post -Uri $logUrl -Headers $logHeaders -ContentType 'application/json' `
        -Body (@{ query = $logQuery } | ConvertTo-Json -Compress) -TimeoutSec 60
    if ($logs.tables[0].rows.Count -gt 0) {
        Write-Output 'Native LLM logging passed: synthetic request and response were found under the same correlation ID.'
        return
    }
    Start-Sleep -Seconds 20
} while ([DateTime]::UtcNow -lt $deadline)
throw 'Inference and diagnostic configuration succeeded, but matching native Responses input/output logs were not found before the deadline.'
