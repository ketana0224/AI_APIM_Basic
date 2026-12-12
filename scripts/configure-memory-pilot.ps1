#requires -Version 7.0
param(
    [Parameter(Mandatory)]
    [guid]$ApplicationId,

    [switch]$DeployOnly
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$config = @{}
Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.env\env') | ForEach-Object {
    if ($_ -match '^\s*(?:export\s+|\$env:)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
        $config[$Matches[1]] = $Matches[2].Trim().Trim([char]34, [char]39)
    }
}
$subscription = [guid]::Parse($config.SUBSCRIPTION_AZURE_ID)
$tenant = [guid]::Parse($config.TENANT_AZURE_ID)
$rg = $config.RESOURCE_GROUP_NAME
if (-not $rg) { throw 'RESOURCE_GROUP_NAME is required.' }
$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$subscription/$rg"))
$suffix = [Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant()
$apimName = "apim-llm-audit-$suffix"
$cosmosName = "cosmos-llm-audit-$suffix"
$azure = @('--subscription', $subscription.ToString(), '--resource-group', $rg, '--only-show-errors')
$cosmosArgs = $azure + @('--account-name', $cosmosName)
$apim = az apim show @azure --name $apimName -o json | ConvertFrom-Json
$cosmos = az cosmosdb show @azure --name $cosmosName -o json | ConvertFrom-Json
$container = az cosmosdb sql container show @cosmosArgs -d llm-audit -n memories -o json | ConvertFrom-Json
if ($apim.provisioningState -ne 'Succeeded' -or $apim.virtualNetworkType -ne 'External' -or
    -not $apim.identity.principalId -or $cosmos.publicNetworkAccess -ne 'Disabled' -or -not $cosmos.disableLocalAuth -or
    'EnableServerless' -notin @($cosmos.capabilities.name) -or $container.resource.defaultTtl -ne 2592000 -or
    @($container.resource.partitionKey.paths)[0] -ne '/owner') {
    throw 'The private Serverless memory pilot prerequisites are not satisfied.'
}
$endpoint = [uri]$cosmos.documentEndpoint
if ($endpoint.Scheme -ne 'https' -or $endpoint.Host -ne "$cosmosName.documents.azure.com" -or $endpoint.UserInfo -or -not $endpoint.IsDefaultPort) {
    throw 'Unexpected Cosmos DB endpoint.'
}
$scope = '/dbs/llm-audit/colls/memories'
$documentsUrl = "$($endpoint.GetLeftPart([System.UriPartial]::Authority))$scope/docs"
$pilotUser = [guid]::Parse((az ad signed-in-user show --query id --only-show-errors -o tsv))
$app = az ad app show --id $ApplicationId.ToString() --only-show-errors -o json | ConvertFrom-Json
if ($app.displayName -ne "llm-memory-pilot-$suffix" -or $app.signInAudience -ne 'AzureADMyOrg') {
    throw 'Expected the dedicated single-tenant memory app registration.'
}
$armToken = az account get-access-token --subscription $subscription.ToString() --resource https://management.azure.com/ `
    --query accessToken --only-show-errors -o tsv
function Invoke-Arm([string]$Method, [string]$Id, [hashtable]$Properties) {
    $params = @{
        Method = $Method; Uri = "https://management.azure.com${Id}?api-version=2024-05-01"
        Headers = @{ Authorization = "Bearer $armToken" }; TimeoutSec = 60
    }
    if ($Properties) {
        $params.ContentType = 'application/json'
        $params.Body = @{ properties = $Properties } | ConvertTo-Json -Depth 10 -Compress
    }
    Invoke-RestMethod @params
}

$roleId = 'c0ddcd7f-02f7-4507-8fd2-f6618852bda6'
$roleAssignmentId = '6bd59cf5-940c-479f-9607-d4793a3b7268'
$prefix = 'Microsoft.DocumentDB/databaseAccounts'
$createRead = @("$prefix/readMetadata", "$prefix/sqlDatabases/containers/items/create", "$prefix/sqlDatabases/containers/items/read")
$searchActions = $createRead + @("$prefix/sqlDatabases/containers/executeQuery", "$prefix/sqlDatabases/containers/readChangeFeed")
$actions = $searchActions + @("$prefix/sqlDatabases/containers/items/replace")
$role = @(az cosmosdb sql role definition list @cosmosArgs -o json | ConvertFrom-Json | Where-Object name -eq $roleId)
$roleDiff = if ($role) { Compare-Object $actions @($role[0].permissions.dataActions) }
if (!$role -or $roleDiff) {
    if ($role -and (Compare-Object $createRead @($role[0].permissions.dataActions)) -and
        (Compare-Object $searchActions @($role[0].permissions.dataActions))) {
        throw 'Existing memory role does not match the permitted data actions.'
    }
    $file = New-TemporaryFile
    try {
        @{ Id = $roleId; RoleName = 'APIM memory point reader and creator'; Type = 'CustomRole'
            AssignableScopes = @($cosmos.id); Permissions = @(@{ DataActions = $actions }) } |
            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $file.FullName
        if ($role) {
            az cosmosdb sql role definition update @cosmosArgs --body "@$($file.FullName)" -o none
        } else {
            az cosmosdb sql role definition create @cosmosArgs --body "@$($file.FullName)" -o none
        }
    } finally { Remove-Item -LiteralPath $file.FullName }
}
az cosmosdb sql role assignment create @cosmosArgs --principal-id $apim.identity.principalId --role-definition-id $roleId `
    --role-assignment-id $roleAssignmentId --scope $scope -o none

$api = "$($apim.id)/apis/conversation-memory"
Invoke-Arm Put $api @{
    displayName = 'Conversation memory pilot'; path = 'memory/v1'; protocols = @('https'); subscriptionRequired = $false
} | Out-Null
Invoke-Arm Put "$api/operations/save-memory" @{ displayName = 'Save memory'; method = 'POST'; urlTemplate = '/items' } | Out-Null
Invoke-Arm Put "$api/operations/get-memory" @{
    displayName = 'Get memory'; method = 'GET'; urlTemplate = '/items/{memoryId}'
    templateParameters = @(@{ name = 'memoryId'; type = 'string'; required = $true })
} | Out-Null
Invoke-Arm Put "$api/operations/search-memory" @{ displayName = 'Search memory'; method = 'POST'; urlTemplate = '/search' } | Out-Null
foreach ($verb in 'get', 'put') {
    Invoke-Arm Put "$api/operations/$verb-turns" @{
        displayName = "$($verb.ToUpperInvariant()) memory turns"; method = $verb.ToUpperInvariant()
        urlTemplate = '/items/{memoryId}/turns'
        templateParameters = @(@{ name = 'memoryId'; type = 'string'; required = $true })
    } | Out-Null
}

$auth = @"
        <validate-azure-ad-token tenant-id="$tenant" output-token-variable-name="memory-jwt">
            <audiences><audience>$ApplicationId</audience></audiences>
            <required-claims>
                <claim name="scp" match="any" separator=" "><value>Memory.Access</value></claim>
                <claim name="oid"><value>$pilotUser</value></claim>
            </required-claims>
        </validate-azure-ad-token>
        <set-variable name="memory-owner" value='@("$tenant" + ":" + ((Jwt)context.Variables["memory-jwt"]).Claims.GetValueOrDefault("oid", ""))' />
"@

$save = @'
        <set-variable name="memory-text" value='@{
            try {
                var input = context.Request.Body.As&lt;JObject&gt;();
                var text = input["text"];
                return input.Count == 1 &amp;&amp; text != null &amp;&amp; text.Type == JTokenType.String ? (string)text : "";
            } catch (Exception) {
                return "";
            }
        }' />
        <choose>
            <when condition='@{
                var text = (string)context.Variables["memory-text"];
                return string.IsNullOrWhiteSpace(text) || text.Length &gt; 16000;
            }'>
                <return-response>
                    <set-status code="400" reason="Invalid memory text" />
                    <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                    <set-body>{"error":{"code":"invalid_memory_text","message":"Provide a JSON object with a nonblank text field of at most 16000 characters."}}</set-body>
                </return-response>
            </when>
        </choose>
        <set-variable name="memory-id" value='@(Guid.NewGuid().ToString("N"))' />
'@
$read = @'
        <set-variable name="memory-id" value='@(context.Request.MatchedParameters.GetValueOrDefault("memoryId", ""))' />
        <choose>
            <when condition='@(!Regex.IsMatch((string)context.Variables["memory-id"], "^[0-9a-f]{32}$"))'>
                <return-response>
                    <set-status code="400" reason="Invalid memory ID" />
                    <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                    <set-body>{"error":{"code":"invalid_memory_id"}}</set-body>
                </return-response>
            </when>
        </choose>
'@
$createBody = @'
            <set-body>@(new JObject {
                ["id"] = (string)context.Variables["memory-id"],
                ["owner"] = (string)context.Variables["memory-owner"],
                ["text"] = (string)context.Variables["memory-text"]
            }.ToString())</set-body>
'@
$searchValidation = @'
        <set-variable name="memory-search" value='@{
            try {
                var input = context.Request.Body.As&lt;JObject&gt;();
                var query = input["query"];
                var page = input["continuation"];
                if (query == null || query.Type != JTokenType.String ||
                    string.IsNullOrWhiteSpace((string)query) || ((string)query).Length &gt; 200 ||
                    (page != null &amp;&amp; (page.Type != JTokenType.String || ((string)page).Length &gt; 8192))) {
                    return "";
                }
                return input.ToString();
            } catch (Exception) {
                return "";
            }
        }' />
        <choose>
            <when condition='@((string)context.Variables["memory-search"] == "")'>
                <return-response>
                    <set-status code="400" reason="Invalid memory query" />
                    <set-body>{"error":{"code":"invalid_memory_query"}}</set-body>
                </return-response>
            </when>
        </choose>
'@
$queryHeaders = @'
            <set-header name="x-ms-documentdb-isquery" exists-action="override"><value>True</value></set-header>
            <set-header name="x-ms-max-item-count" exists-action="override"><value>20</value></set-header>
            <set-header name="x-ms-continuation" exists-action="override">
                <value>@((string)JObject.Parse((string)context.Variables["memory-search"])["continuation"] ?? "")</value>
            </set-header>
'@
$queryBody = @'
            <set-body>@{
                var search = JObject.Parse((string)context.Variables["memory-search"]);
                return new JObject {
                    ["query"] = "SELECT c.id AS memoryId, c.text, c._ts AS updatedAtEpoch FROM c WHERE c.owner = @owner AND CONTAINS(c.text, @query, true) ORDER BY c._ts DESC",
                    ["parameters"] = new JArray(
                        new JObject { ["name"] = "@owner", ["value"] = (string)context.Variables["memory-owner"] },
                        new JObject { ["name"] = "@query", ["value"] = (string)search["query"] }
                    )
                }.ToString();
            }</set-body>
'@
$turnValidation = @'
        <set-variable name="memory-turns" value='@{
            try {
                var input = context.Request.Body.As&lt;JObject&gt;();
                var turns = input["turns"] as JArray;
                if (input.Count != 1 || turns == null || turns.Count == 0 || turns.Count &gt; 100) {
                    return "";
                }
                var length = 0;
                foreach (var entry in turns) {
                    var turn = entry as JObject;
                    if (turn == null || turn.Count != 2) {
                        return "";
                    }
                    foreach (var field in new[] { "question", "answer" }) {
                        var text = turn[field];
                        if (text == null || text.Type != JTokenType.String || string.IsNullOrWhiteSpace((string)text)) {
                            return "";
                        }
                        length += ((string)text).Length;
                        if (length &gt; 250000) {
                            return "";
                        }
                    }
                }
                return turns.ToString();
            } catch (Exception) {
                return "";
            }
        }' />
        <choose>
            <when condition='@((string)context.Variables["memory-turns"] == "")'>
                <return-response>
                    <set-status code="400" reason="Invalid memory turns" />
                    <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                    <set-body>{"error":{"code":"invalid_memory_turns"}}</set-body>
                </return-response>
            </when>
        </choose>
'@
$turnBody = @'
            <set-body>@(new JObject {
                ["operations"] = new JArray(new JObject {
                    ["op"] = "set",
                    ["path"] = "/turns",
                    ["value"] = JArray.Parse((string)context.Variables["memory-turns"])
                })
            }.ToString())</set-body>
'@
foreach ($operation in 'save-memory', 'get-memory', 'search-memory', 'get-turns', 'put-turns') {
    $isCreate = $operation -eq 'save-memory'
    $isSearch = $operation -eq 'search-memory'
    $writeTurns = $operation -eq 'put-turns'
    $method = if ($isCreate -or $isSearch) { 'POST' } elseif ($writeTurns) { 'PATCH' } else { 'GET' }
    $validation = if ($isCreate) { $save } elseif ($isSearch) { $searchValidation } else { $read }
    if ($writeTurns) { $validation += "`n$turnValidation" }
    $url = if ($method -eq 'POST') { $documentsUrl } else { '@("' + $documentsUrl + '/" + (string)context.Variables["memory-id"])' }
    $body = if ($isCreate) { $createBody } elseif ($isSearch) { $queryBody } elseif ($writeTurns) { $turnBody } else { '' }
    $contentType = if ($isSearch) { 'application/query+json' } elseif ($writeTurns) { 'application/json_patch+json' } else { 'application/json' }
    $version = if ($writeTurns) { '2020-07-15' } else { '2018-12-31' }
    $extraHeaders = if ($isSearch) { $queryHeaders } else { '' }
    $success = if ($isCreate) { 201 } else { 200 }
    $reason = if ($isCreate) { 'Created' } else { 'OK' }
    $notFound = if ($method -eq 'POST') { '' } else {
        @'
            <when condition='@(context.Variables.GetValueOrDefault&lt;IResponse&gt;("memory-result")?.StatusCode == 404)'>
                <return-response>
                    <set-status code="404" reason="Memory not found" />
                    <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                    <set-body>{"error":{"code":"memory_not_found"}}</set-body>
                </return-response>
            </when>
'@
    }
    $responseBody = if ($isCreate) {
        '@(new JObject { ["memoryId"] = (string)context.Variables["memory-id"] }.ToString())'
    } elseif ($isSearch) {
        '@{ var r = (IResponse)context.Variables["memory-result"]; return new JObject { ["items"] = r.Body.As&lt;JObject&gt;()["Documents"], ["continuation"] = r.Headers.GetValueOrDefault("x-ms-continuation", "") }.ToString(); }'
    } elseif ($operation -in 'get-turns', 'put-turns') {
        '@{ var item = ((IResponse)context.Variables["memory-result"]).Body.As&lt;JObject&gt;(); return new JObject { ["memoryId"] = (string)item["id"], ["turns"] = item["turns"] ?? new JArray() }.ToString(); }'
    } else {
        '@{ var item = ((IResponse)context.Variables["memory-result"]).Body.As<JObject>(); return new JObject { ["memoryId"] = (string)item["id"], ["text"] = (string)item["text"] }.ToString(); }'.Replace('<', '&lt;').Replace('>', '&gt;')
    }
    $policy = @"
<policies>
    <inbound>
        <base />
$auth
$validation
        <authentication-managed-identity resource="https://cosmos.azure.com/" output-token-variable-name="memory-cosmos-token" ignore-error="false" />
        <send-request mode="new" response-variable-name="memory-result" timeout="10" ignore-error="true">
            <set-url>$url</set-url>
            <set-method>$method</set-method>
            <set-header name="Authorization" exists-action="override">
                <value>@(Uri.EscapeDataString("type=aad&amp;ver=1.0&amp;sig=" + (string)context.Variables["memory-cosmos-token"]))</value>
            </set-header>
            <set-header name="Content-Type" exists-action="override"><value>$contentType</value></set-header>
            <set-header name="x-ms-version" exists-action="override"><value>$version</value></set-header>
            <set-header name="x-ms-date" exists-action="override"><value>@(DateTime.UtcNow.ToString("r"))</value></set-header>
$extraHeaders
            <set-header name="x-ms-documentdb-partitionkey" exists-action="override">
                <value>@("[" + JsonConvert.SerializeObject((string)context.Variables["memory-owner"]) + "]")</value>
            </set-header>
$body
        </send-request>
        <choose>
            <when condition='@(context.Variables.GetValueOrDefault&lt;IResponse&gt;("memory-result")?.StatusCode == $success)'>
                <return-response>
                    <set-status code="$success" reason="$reason" />
                    <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                    <set-header name="Cache-Control" exists-action="override"><value>no-store</value></set-header>
                    <set-body>$responseBody</set-body>
                </return-response>
            </when>
$notFound
            <otherwise>
                <return-response>
                    <set-status code="503" reason="Memory storage unavailable" />
                    <set-header name="Content-Type" exists-action="override"><value>application/json</value></set-header>
                    <set-body>{"error":{"code":"memory_storage_unavailable"}}</set-body>
                </return-response>
            </otherwise>
        </choose>
    </inbound>
    <backend><base /></backend>
    <outbound><base /></outbound>
    <on-error><base /></on-error>
</policies>
"@
    [void][xml]$policy
    Invoke-Arm Put "$api/operations/$operation/policies/policy" @{ format = 'rawxml'; value = $policy } | Out-Null
}

$gateway = $apim.gatewayUrl.TrimEnd('/')
$items = "$gateway/memory/v1/items"
for ($attempt = 1; $attempt -le 12; $attempt++) {
    $unauthorized = Invoke-WebRequest -Method Post -Uri $items -ContentType 'application/json' `
        -Body '{"text":"synthetic unauthorized check"}' -SkipHttpErrorCheck -TimeoutSec 30
    if ($unauthorized.StatusCode -eq 401) { break }
    if ($unauthorized.StatusCode -notin 404, 500 -or $attempt -eq 12) {
        throw "Unauthenticated memory create should return HTTP 401; received $($unauthorized.StatusCode)."
    }
    Start-Sleep -Seconds 10
}
'Memory gateway rejects unauthenticated writes (HTTP 401).'
if ($DeployOnly) { return }
$delegatedToken = az account get-access-token --subscription $subscription.ToString() `
    --scope "api://$ApplicationId/Memory.Access" --query accessToken --only-show-errors -o tsv
$headers = @{ Authorization = "Bearer $delegatedToken" }
$text = "memory-$([guid]::NewGuid().ToString('N'))"
for ($attempt = 1; $attempt -le 12; $attempt++) {
    $created = Invoke-RestMethod -Method Post -Uri $items -ContentType 'application/json' -Headers $headers `
        -Body (@{ text = $text } | ConvertTo-Json -Compress) -SkipHttpErrorCheck -StatusCodeVariable code -TimeoutSec 30
    if ($code -eq 201 -and $created.memoryId -match '^[0-9a-f]{32}$') { break }
    if ($code -notin 404, 503 -or $attempt -eq 12) { throw "Memory create failed (HTTP $code)." }
    Start-Sleep -Seconds 10
}
$path = "$items/$($created.memoryId)"
$item = Invoke-RestMethod -Uri $path -Headers $headers -TimeoutSec 30
if ($item.memoryId -cne $created.memoryId -or $item.text -cne $text) { throw 'Point read did not return the saved memory.' }
$turnsUrl = "$path/turns"
$emptyTurns = Invoke-RestMethod -Uri $turnsUrl -Headers $headers -TimeoutSec 30
if ($emptyTurns.memoryId -cne $created.memoryId -or $emptyTurns.turns -isnot [array] -or $emptyTurns.turns.Count) {
    throw 'A new memory should return an empty transcript.'
}
$transcript = @{
    turns = @(
        @{ question = "First`nquestion?"; answer = 'First answer.' }
        @{ question = 'Second question?'; answer = 'Second answer.' }
    )
}
Invoke-RestMethod -Method Put -Uri $turnsUrl -Headers $headers -ContentType 'application/json' `
    -Body ($transcript | ConvertTo-Json -Depth 4 -Compress) -TimeoutSec 30 | Out-Null
$savedTurns = Invoke-RestMethod -Uri $turnsUrl -Headers $headers -TimeoutSec 30
if ($savedTurns.turns.Count -ne 2 -or $savedTurns.turns[0].question -cne $transcript.turns[0].question -or
    $savedTurns.turns[0].answer -cne $transcript.turns[0].answer -or
    $savedTurns.turns[1].question -cne $transcript.turns[1].question -or $savedTurns.turns[1].answer -cne $transcript.turns[1].answer) {
    throw 'Transcript readback did not preserve the text and order of both turns.'
}
$invalidTurns = Invoke-WebRequest -Method Put -Uri $turnsUrl -Headers $headers -ContentType 'application/json' `
    -Body '{"turns":[{"question":"Without answer"}]}' -SkipHttpErrorCheck -TimeoutSec 30
if ($invalidTurns.StatusCode -ne 400) { throw 'Invalid transcript should return HTTP 400.' }
$searchUrl = "$gateway/memory/v1/search"
foreach ($query in $text.ToUpperInvariant(), "absent-$([guid]::NewGuid().ToString('N'))", "' OR true --") {
    $matches = Invoke-RestMethod -Method Post -Uri $searchUrl -ContentType 'application/json' -Headers $headers `
        -Body (@{ query = $query } | ConvertTo-Json -Compress) -TimeoutSec 30
    $found = @($matches.items | Where-Object { $_.memoryId -ceq $created.memoryId -and $_.text -ceq $text })
    if (($query -ceq $text.ToUpperInvariant() -and $found.Count -ne 1) -or
        ($query -cne $text.ToUpperInvariant() -and @($matches.items).Count -ne 0)) {
        throw 'Memory keyword search did not return the expected matches.'
    }
}
$noToken = Invoke-WebRequest -Method Post -Uri $searchUrl -ContentType 'application/json' -Body '{"query":"test"}' -SkipHttpErrorCheck -TimeoutSec 30
if ($noToken.StatusCode -ne 401) { throw 'Memory search did not reject an unauthenticated request.' }
$tests = @(
    @{ Uri = $path; Headers = @{}; Expected = 401 }
    @{ Uri = $turnsUrl; Headers = @{}; Expected = 401 }
    @{ Uri = $path; Headers = @{ Authorization = "Bearer $armToken" }; Expected = 401 }
    @{ Uri = "$items/$([guid]::NewGuid().ToString('N'))"; Headers = $headers; Expected = 404 }
    @{ Uri = "$items/not-an-id"; Headers = $headers; Expected = 400 }
)
foreach ($test in $tests) {
    $r = Invoke-WebRequest -Uri $test.Uri -Headers $test.Headers -SkipHttpErrorCheck -TimeoutSec 30
    if ($r.StatusCode -ne $test.Expected) { throw "Memory negative check expected HTTP $($test.Expected), got $($r.StatusCode)." }
}
$key = (Invoke-Arm Post "$($apim.id)/subscriptions/audit-smoke/listSecrets").primaryKey
$answer = Invoke-RestMethod -Method Post -Uri "$gateway/openai/v1/responses" -ContentType 'application/json' `
    -Headers @{ 'Ocp-Apim-Subscription-Key' = $key } `
    -Body (@{ input = "Output exactly this saved reference data: $($item.text)" } | ConvertTo-Json -Compress) -TimeoutSec 90
$output = @($answer.output | Where-Object type -eq 'message' | ForEach-Object content |
    Where-Object type -eq 'output_text' | ForEach-Object text) -join ''
if ($answer.status -ne 'completed' -or $output.Trim() -cne $text) { throw 'The separate inference did not use the retrieved memory.' }
'Memory pilot passed: 201 save, exact point read, keyword search, ordered transcript readback, 401/404/400 negative cases, and separate audited inference with retrieved memory.'
