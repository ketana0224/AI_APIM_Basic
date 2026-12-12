#requires -Version 7.0
param(
    [Parameter(Mandatory)]
    [guid]$ApplicationId,

    [ValidateRange(1024, 65535)]
    [int]$Port = 8787
)

$ErrorActionPreference = 'Stop'
$config = @{}
Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.env\env') | ForEach-Object {
    if ($_ -match '^\s*(?:export\s+|\$env:)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
        $config[$Matches[1]] = $Matches[2].Trim().Trim([char]34, [char]39)
    }
}
$subscription = [guid]::Parse($config.SUBSCRIPTION_AZURE_ID)
if (-not $config.RESOURCE_GROUP_NAME) { throw 'RESOURCE_GROUP_NAME is required.' }
$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$subscription/$($config.RESOURCE_GROUP_NAME)"))
$suffix = [Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant()
$gateway = "https://apim-llm-audit-$suffix.azure-api.net"
$scope = "api://$ApplicationId/Memory.Access"
$origin = "http://127.0.0.1:$Port"
$localKey = [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
$page = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'memory-search.html') -Raw

function Send-Response($Response, [int]$Status, [string]$ContentType, [string]$Body) {
    $Response.StatusCode = $Status
    $Response.ContentType = $ContentType
    $Response.Headers['Cache-Control'] = 'no-store'
    $Response.Headers['X-Content-Type-Options'] = 'nosniff'
    $Response.Headers['Content-Security-Policy'] = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("$origin/")
$listener.Start()
Write-Host "Saved response history: $origin/#$localKey (Ctrl+C to stop)"
try {
    while ($listener.IsListening) {
        $pending = $listener.GetContextAsync()
        while (-not $pending.Wait(500)) {}
        $context = $pending.GetAwaiter().GetResult()
        $request = $context.Request
        $response = $context.Response
        try {
            if ($request.Headers['Host'] -ne "127.0.0.1:$Port") {
                Send-Response $response 403 'text/plain; charset=utf-8' 'Invalid local host.'
                continue
            }
            if ($request.HttpMethod -eq 'GET' -and $request.Url.AbsolutePath -eq '/') {
                Send-Response $response 200 'text/html; charset=utf-8' $page
                continue
            }
            $path = $request.Url.AbsolutePath
            $isSearch = $path -ceq '/history/search'
            $isHistory = $path -cmatch '\A/responses/saved_[0-9a-f]{32}/history\z'
            if ($request.HttpMethod -ne 'POST' -or (-not $isSearch -and -not $isHistory)) {
                Send-Response $response 404 'application/json' '{"error":"not_found"}'
                continue
            }
            $providedKey = $request.Headers['X-Local-Memory']
            if ($request.Headers['Origin'] -ne $origin -or $providedKey.Length -ne $localKey.Length -or
                -not [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals(
                    [System.Text.Encoding]::UTF8.GetBytes($providedKey), [System.Text.Encoding]::UTF8.GetBytes($localKey))) {
                Send-Response $response 403 'application/json' '{"error":"invalid_local_origin"}'
                continue
            }
            if ($request.Url.Query -or ($isHistory -and $request.HasEntityBody) -or
                ($isSearch -and ($request.ContentLength64 -le 0 -or $request.ContentLength64 -gt 16384 -or
                    $request.ContentType -notmatch '^application/json(?:;|$)'))) {
                Send-Response $response 400 'application/json' '{"error":"invalid_request"}'
                continue
            }
            $token = az account get-access-token --subscription $subscription.ToString() --scope $scope `
                --query accessToken --only-show-errors -o tsv 2>$null
            if ($LASTEXITCODE -ne 0 -or -not $token) {
                Write-Warning 'Unable to acquire the delegated Entra token. Sign in to Azure CLI with Memory.Access.'
                Send-Response $response 401 'application/json' '{"error":"entra_login_required"}'
                continue
            }
            $upstream = @{
                Uri = "$gateway/secure-openai/v1$path"; Method = 'Get'; Headers = @{ Authorization = "Bearer $token" }
                SkipHttpErrorCheck = $true; TimeoutSec = 40
            }
            if ($isSearch) {
                $reader = [System.IO.StreamReader]::new($request.InputStream, [System.Text.Encoding]::UTF8)
                try { $upstream.Body = $reader.ReadToEnd() } finally { $reader.Dispose() }
                $upstream.Method = 'Post'
                $upstream.ContentType = 'application/json'
            }
            $result = Invoke-WebRequest @upstream
            Send-Response $response $result.StatusCode 'application/json; charset=utf-8' $result.Content
        } catch {
            Write-Warning "Local memory search failed: $($_.Exception.GetType().Name)."
            Send-Response $response 502 'application/json' '{"error":"gateway_unreachable"}'
        } finally { $response.Close() }
    }
} finally { $listener.Close() }
