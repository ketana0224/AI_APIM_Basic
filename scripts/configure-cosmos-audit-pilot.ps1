#requires -Version 7.0
param(
    [Parameter(Mandatory)]
    [string]$ExpectedDeployment,

    [switch]$VerifyReadback
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$config = @{}
Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.env\env') | ForEach-Object {
    if ($_ -match '^\s*(?:export\s+|\$env:)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
        $config[$Matches[1]] = $Matches[2].Trim().Trim([char]34, [char]39)
    }
}
$subscription = $config.SUBSCRIPTION_AZURE_ID
$resourceGroup = $config.RESOURCE_GROUP_NAME
if (-not $subscription -or -not $resourceGroup) { throw 'The audit pilot subscription and resource group are required.' }

$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$subscription/$resourceGroup"))
$suffix = [Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant()
$apimName = "apim-llm-audit-$suffix"
$cosmosName = "cosmos-llm-audit-$suffix"
$cosmosArgs = @('--subscription', $subscription, '--resource-group', $resourceGroup, '--account-name', $cosmosName, '--only-show-errors')

$apim = az apim show --subscription $subscription --resource-group $resourceGroup --name $apimName --only-show-errors -o json | ConvertFrom-Json
$cosmos = az cosmosdb show --subscription $subscription --resource-group $resourceGroup --name $cosmosName --only-show-errors -o json | ConvertFrom-Json
$container = az cosmosdb sql container show @cosmosArgs --database-name llm-audit --name exchanges -o json | ConvertFrom-Json
if ($apim.provisioningState -ne 'Succeeded' -or -not $apim.identity.principalId) {
    throw 'APIM with managed identity must be ready.'
}
$approvedPrivateEndpoints = @($cosmos.privateEndpointConnections |
    Where-Object { $_.privateLinkServiceConnectionState.status -eq 'Approved' -or
        $_.properties.privateLinkServiceConnectionState.status -eq 'Approved' })
if ($cosmos.publicNetworkAccess -eq 'Disabled' -and
    ($apim.virtualNetworkType -eq 'None' -or $approvedPrivateEndpoints.Count -eq 0)) {
    throw 'Public Cosmos DB access is disabled. Configure an approved private network path for APIM and the verifier before installing the audit policy.'
}
if (-not $cosmos.disableLocalAuth -or @($cosmos.locations).Count -ne 1 -or
    $container.resource.defaultTtl -ne 2592000 -or @($container.resource.partitionKey.paths)[0] -ne '/requestId') {
    throw 'Cosmos DB must use Entra-only access, one region, and a 30-day audit container.'
}
if ($cosmos.enableFreeTier) {
    $throughput = az cosmosdb sql container throughput show @cosmosArgs --database-name llm-audit --name exchanges -o json | ConvertFrom-Json
    if ($throughput.resource.throughput -ne 400 -or $throughput.resource.autoscaleSettings) {
        throw 'The free-tier pilot must use fixed 400 RU/s.'
    }
} elseif ('EnableServerless' -notin @($cosmos.capabilities.name)) {
    throw 'Cosmos DB must use Free Tier or Serverless.'
}
$cosmosEndpoint = [uri]$cosmos.documentEndpoint
if ($cosmosEndpoint.Scheme -ne 'https' -or -not $cosmosEndpoint.IsDefaultPort -or $cosmosEndpoint.UserInfo -or
    $cosmosEndpoint.Host -ne "$cosmosName.documents.azure.com") {
    throw 'Cosmos DB did not return the expected HTTPS data-plane endpoint.'
}
$scope = '/dbs/llm-audit/colls/exchanges'
$documentsUrl = "$($cosmosEndpoint.GetLeftPart([System.UriPartial]::Authority))$scope/docs"

function Get-AzureToken([string]$Resource) {
    az account get-access-token --subscription $subscription --resource $Resource --query accessToken --only-show-errors -o tsv
}

$armHeaders = @{ Authorization = "Bearer $(Get-AzureToken 'https://management.azure.com/')" }
function Invoke-Arm([string]$Method, [string]$Id, [string]$Version, [hashtable]$Properties) {
    $request = @{
        Method = $Method; Uri = "https://management.azure.com${Id}?api-version=$Version"
        Headers = $armHeaders; TimeoutSec = 60
    }
    if ($Properties) {
        $request.ContentType = 'application/json'
        $request.Body = @{ properties = $Properties } | ConvertTo-Json -Depth 15 -Compress
    }
    Invoke-RestMethod @request
}

$writerRole = '41dc6765-a833-4c54-aa62-3a8bbee59c76'
$writerAssignment = '43df93e9-24fb-46a9-9a7c-6302ea39b175'
$dataPrefix = 'Microsoft.DocumentDB/databaseAccounts'
$role = @{
    Id = $writerRole
    RoleName = 'APIM audit item creator'
    Type = 'CustomRole'
    AssignableScopes = @($cosmos.id)
    Permissions = @(@{ DataActions = @("$dataPrefix/readMetadata", "$dataPrefix/sqlDatabases/containers/items/create") })
}
$roleJson = New-TemporaryFile
try {
    $role | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $roleJson.FullName
    $existingRole = @(az cosmosdb sql role definition list @cosmosArgs -o json | ConvertFrom-Json |
        Where-Object name -eq $writerRole)
    if (-not $existingRole) {
        az cosmosdb sql role definition create @cosmosArgs --body "@$($roleJson.FullName)" -o none
    } elseif (Compare-Object @($role.Permissions[0].DataActions) @($existingRole[0].permissions[0].dataActions)) {
        throw 'The existing Cosmos role does not match the permitted audit-write data actions.'
    }
} finally {
    Remove-Item -LiteralPath $roleJson.FullName -ErrorAction Stop
}
az cosmosdb sql role assignment create @cosmosArgs --principal-id $apim.identity.principalId --role-definition-id $writerRole `
    --role-assignment-id $writerAssignment --scope $scope -o none

function New-AuditWritePolicy([string]$Phase, [string]$BodySide, [int]$OversizeCode, [string]$OversizeReason) {
    $statusField = if ($Phase -eq 'output') { '["statusCode"] = context.Response.StatusCode,' } else { '' }
    @"
        <set-variable name="cosmos-audit-record-$Phase" value='@{
            return new JObject {
                ["id"] = "$Phase",
                ["requestId"] = context.RequestId.ToString(),
                ["phase"] = "$Phase",
                ["recordedAtUtc"] = DateTime.UtcNow.ToString("o"),
                $statusField
                ["body"] = context.$BodySide.Body.As&lt;string&gt;(preserveContent: true)
            }.ToString();
        }' />
        <choose>
            <when condition='@(System.Text.Encoding.UTF8.GetByteCount((string)context.Variables["cosmos-audit-record-$Phase"]) &gt; 2000000)'>
                <return-response>
                    <set-status code="$OversizeCode" reason="$OversizeReason" />
                    <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                    <set-body>{"error":{"code":"audit_${Phase}_too_large"}}</set-body>
                </return-response>
            </when>
        </choose>
        <authentication-managed-identity resource="https://cosmos.azure.com/" output-token-variable-name="cosmos-audit-token" ignore-error="false" />
        <send-request mode="new" response-variable-name="cosmos-audit-result-$Phase" timeout="10" ignore-error="true">
            <set-url>$documentsUrl</set-url>
            <set-method>POST</set-method>
            <set-header name="Authorization" exists-action="override">
                <value>@(Uri.EscapeDataString("type=aad&amp;ver=1.0&amp;sig=" + (string)context.Variables["cosmos-audit-token"]))</value>
            </set-header>
            <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
            <set-header name="x-ms-version" exists-action="override"><value>2018-12-31</value></set-header>
            <set-header name="x-ms-date" exists-action="override"><value>@(DateTime.UtcNow.ToString("r"))</value></set-header>
            <set-header name="x-ms-documentdb-partitionkey" exists-action="override">
                <value>@("[" + JsonConvert.SerializeObject(context.RequestId.ToString()) + "]")</value>
            </set-header>
            <set-body>@((string)context.Variables["cosmos-audit-record-$Phase"])</set-body>
        </send-request>
        <choose>
            <when condition='@{
                var result = context.Variables.GetValueOrDefault&lt;IResponse&gt;("cosmos-audit-result-$Phase");
                if (result == null || result.StatusCode != 201) {
                    return true;
                }

                var saved = result.Body.As&lt;JObject&gt;();
                var expected = JObject.Parse((string)context.Variables["cosmos-audit-record-$Phase"]);
                return !JToken.DeepEquals(saved["id"], expected["id"])
                    || !JToken.DeepEquals(saved["requestId"], expected["requestId"])
                    || !JToken.DeepEquals(saved["body"], expected["body"]);
            }'>
                <return-response>
                    <set-status code="503" reason="Audit storage unavailable" />
                    <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                    <set-header name="X-Audit-Request-Id" exists-action="override"><value>@(context.RequestId.ToString())</value></set-header>
                    <set-body>{"error":{"code":"audit_${Phase}_unavailable"}}</set-body>
                </return-response>
            </when>
        </choose>
"@
}

$inputPolicy = New-AuditWritePolicy input Request 413 'Request too large for audit'
$outputPolicy = New-AuditWritePolicy output Response 502 'Response too large for audit'
$policy = @"
<policies>
    <inbound>
        <base />
$inputPolicy
    </inbound>
    <backend><base /></backend>
    <outbound>
        <base />
$outputPolicy
        <set-header name="X-Audit-Request-Id" exists-action="override"><value>@(context.RequestId.ToString())</value></set-header>
    </outbound>
    <on-error><base /></on-error>
</policies>
"@
[void][xml]$policy
$operation = "$($apim.id)/apis/responses-audit/operations/responses-create"
Invoke-Arm Put "$operation/policies/policy" '2024-05-01' @{ format = 'rawxml'; value = $policy } | Out-Null
$logging = Invoke-Arm Get "$($apim.id)/apis/responses-audit/diagnostics/azuremonitor" '2025-09-01-preview'
if ($logging.properties.largeLanguageModel.logs -ne 'enabled') { throw 'Native LLM diagnostics must remain enabled.' }

$keys = Invoke-Arm Post "$($apim.id)/subscriptions/audit-smoke/listSecrets" '2024-05-01'
if (-not $keys.primaryKey) { throw 'The pilot subscription key is missing.' }
$marker = "cosmos-audit-$([guid]::NewGuid().ToString('N'))"
$inputText = "Output exactly $marker and nothing else."
$gatewayUrl = "$($apim.gatewayUrl.TrimEnd('/'))/openai/v1/responses"
$headers = @{ 'Ocp-Apim-Subscription-Key' = $keys.primaryKey }
for ($attempt = 1; $attempt -le 16; $attempt++) {
    $response = Invoke-WebRequest -Method Post -Uri $gatewayUrl -Headers $headers -ContentType 'application/json' `
        -Body (@{ input = $inputText; stream = $true; store = $true } | ConvertTo-Json -Compress) `
        -SkipHttpErrorCheck -TimeoutSec 90
    if ($response.StatusCode -eq 200 -and $response.Headers.ContainsKey('X-Audit-Request-Id')) { break }
    if ($response.StatusCode -ne 200 -and
        ($response.StatusCode -ne 503 -or -not $response.Content.Contains('audit_input_unavailable'))) {
        throw "Unexpected APIM status $($response.StatusCode); not resubmitting a possibly completed inference."
    }
    if ($attempt -lt 16) { Start-Sleep -Seconds 15 }
}
if ($response.StatusCode -ne 200) { throw 'Audit request storage did not become available before the retry deadline.' }
$auditHeader = @($response.Headers['X-Audit-Request-Id'])
$auditId = [guid]::Empty
if ($auditHeader.Count -ne 1 -or -not [guid]::TryParse([string]$auditHeader[0], [ref]$auditId)) {
    throw 'The gateway did not return a single valid X-Audit-Request-Id header; Cosmos audit enforcement is not verified.'
}
$result = $response.Content | ConvertFrom-Json
$text = @($result.output | Where-Object type -eq 'message' |
    ForEach-Object content | Where-Object type -eq 'output_text' | ForEach-Object text) -join ''
if ($result.status -ne 'completed' -or $text.Trim() -ne $marker) { throw 'Synthetic inference did not produce the expected output.' }
Write-Output 'Cosmos DB verification passed: both writes returned HTTP 201 and echoed the exact stored bodies under the same APIM request ID.'
if (-not $VerifyReadback) { return }

$cosmosToken = Get-AzureToken 'https://cosmos.azure.com/'
$claims = $cosmosToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
$claims += '=' * ((4 - $claims.Length % 4) % 4)
$reader = [guid]::Parse(([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($claims)) | ConvertFrom-Json).oid).ToString()
$readerAssignment = [guid]::NewGuid().ToString()
$readerRole = '00000000-0000-0000-0000-000000000001'
$readerGranted = $false
try {
    az cosmosdb sql role assignment create @cosmosArgs --principal-id $reader --role-definition-id $readerRole `
        --role-assignment-id $readerAssignment --scope $scope -o none
    $readerGranted = $true
    $readHeaders = @{
        Authorization = [uri]::EscapeDataString("type=aad&ver=1.0&sig=$cosmosToken")
        'x-ms-version' = '2018-12-31'
        'x-ms-documentdb-partitionkey' = ConvertTo-Json -InputObject @([string]$auditId) -Compress
    }
    $records = @{}
    foreach ($phase in 'input', 'output') {
        for ($attempt = 1; $attempt -le 16; $attempt++) {
            $readHeaders['x-ms-date'] = [DateTime]::UtcNow.ToString('r')
            $record = Invoke-RestMethod -Uri "$documentsUrl/$phase" -Headers $readHeaders -SkipHttpErrorCheck `
                -StatusCodeVariable code -TimeoutSec 30
            if ($code -eq 200) { $records[$phase] = $record; break }
            if ($code -ne 403 -or $attempt -eq 16) { throw "Cosmos audit item '$phase' could not be read (HTTP $code)." }
            Start-Sleep -Seconds 15
        }
    }
    $savedInput = $records.input.body | ConvertFrom-Json
    if ($savedInput.input -cne $inputText -or $savedInput.model -cne $ExpectedDeployment -or
        $savedInput.store -ne $false -or $savedInput.stream -ne $false -or
        $records.output.statusCode -ne 200 -or $records.output.body -cne $response.Content) {
        throw 'Cosmos DB did not retain the exact synthetic input and the complete client response.'
    }
    Write-Output 'Cosmos DB verification passed: input and exact response were independently read under the same APIM request ID.'
} finally {
    if ($readerGranted) { az cosmosdb sql role assignment delete @cosmosArgs --role-assignment-id $readerAssignment --yes -o none }
}
