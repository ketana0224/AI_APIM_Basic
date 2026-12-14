#requires -Version 7.0
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-zA-Z0-9._-]+$')]
    [string]$ExpectedAccountName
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
if (-not $rg -or $config.FOUNDRY_AZURE_ACCOUNT -ne $ExpectedAccountName) {
    throw 'The configured Foundry account must match -ExpectedAccountName and have a pilot resource group.'
}
$accounts = @(az cognitiveservices account list --subscription "$subscription" --only-show-errors -o json |
    ConvertFrom-Json | Where-Object name -eq $ExpectedAccountName)
if ($accounts.Count -ne 1) { throw 'The configured Foundry account was not uniquely identified.' }
$account = $accounts[0]
if ($account.kind -notin @('AIServices', 'OpenAI') -or $account.properties.provisioningState -ne 'Succeeded' -or
    -not $account.identity.principalId -or $account.identity.type -notmatch 'SystemAssigned' -or
    $account.identity.tenantId -ne "$tenant") {
    throw 'The Foundry account must be ready and have a system-assigned identity in the configured tenant.'
}
$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$subscription/$rg"))
$suffix = [Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant()
$vaultName = "kv-aoai-$suffix"
$vaultId = "/subscriptions/$subscription/resourceGroups/$rg/providers/Microsoft.KeyVault/vaults/$vaultName"
$vaultUri = "https://$vaultName.vault.azure.net/"
$keyName = 'openai-cmk'
$current = $account.properties.encryption
if ($current.keySource -eq 'Microsoft.KeyVault' -and
    ($current.keyVaultProperties.keyVaultUri.TrimEnd('/') -ne $vaultUri.TrimEnd('/') -or
        $current.keyVaultProperties.keyName -ne $keyName -or $current.keyVaultProperties.identityClientId)) {
    throw 'The Foundry account already uses another CMK configuration; it will not be replaced.'
}

$armToken = az account get-access-token --subscription "$subscription" --resource https://management.azure.com/ `
    --query accessToken --only-show-errors -o tsv
function Get-ArmResource([string]$Id, [string]$Version) {
    $response = Invoke-WebRequest -Uri "https://management.azure.com${Id}?api-version=$Version" `
        -Headers @{ Authorization = "Bearer $armToken" } -SkipHttpErrorCheck -TimeoutSec 90
    if ($response.StatusCode -eq 404) { return $null }
    if ($response.StatusCode -ne 200) {
        throw "ARM lookup for $Id returned HTTP $($response.StatusCode): $($response.Content)"
    }
    $response.Content | ConvertFrom-Json
}
$vault = Get-ArmResource $vaultId '2023-07-01'
if (-not $vault) {
    az keyvault create --subscription "$subscription" -g $rg -n $vaultName -l $account.location --sku standard `
        --enable-rbac-authorization true --enable-purge-protection true --retention-days 90 `
        --public-network-access Disabled --default-action Deny --bypass AzureServices --only-show-errors -o none
    $vault = Get-ArmResource $vaultId '2023-07-01'
}
if (-not $vault -or $vault.location -ne $account.location -or $vault.properties.tenantId -ne "$tenant" -or
    -not $vault.properties.enableRbacAuthorization -or -not $vault.properties.enablePurgeProtection -or
    -not $vault.properties.enableSoftDelete -or $vault.properties.publicNetworkAccess -ne 'Disabled' -or
    $vault.properties.networkAcls.defaultAction -ne 'Deny' -or $vault.properties.networkAcls.bypass -ne 'AzureServices' -or
    @($vault.properties.networkAcls.ipRules).Count -ne 0 -or @($vault.properties.networkAcls.virtualNetworkRules).Count -ne 0) {
    throw 'The dedicated CMK vault does not match the required tenant, region, protection, and restricted network settings.'
}

$keyResource = "$vaultId/keys/$keyName"
$key = Get-ArmResource $keyResource '2023-07-01'
if (-not $key) {
    # ARM creates the key without opening the vault firewall to the deployment host.
    $key = Invoke-RestMethod -Method Put -Uri "https://management.azure.com${keyResource}?api-version=2023-07-01" `
        -Headers @{ Authorization = "Bearer $armToken" } -ContentType 'application/json' -TimeoutSec 90 `
        -Body (@{ properties = @{
            kty = 'RSA'; keySize = 2048; keyOps = @('wrapKey', 'unwrapKey'); attributes = @{ enabled = $true }
        } } | ConvertTo-Json -Depth 8 -Compress)
}
if ($key.properties.kty -ne 'RSA' -or $key.properties.keySize -ne 2048 -or
    -not $key.properties.attributes.enabled -or
    (Compare-Object @('wrapKey', 'unwrapKey') @($key.properties.keyOps))) {
    throw 'The dedicated CMK key must be enabled RSA-2048 with wrapKey and unwrapKey operations.'
}
$keyUri = [uri]$key.properties.keyUriWithVersion
if ($keyUri.Scheme -ne 'https' -or $keyUri.Host -ne "$vaultName.vault.azure.net" -or
    -not $keyUri.IsDefaultPort -or $keyUri.UserInfo -or $keyUri.Query -or $keyUri.Fragment -or
    $keyUri.AbsolutePath -notmatch "^/keys/$keyName/([a-f0-9]{32})$") {
    throw 'Key Vault did not return the expected versioned key URI.'
}
$keyVersion = $keyUri.Segments[-1]
if ($current.keySource -eq 'Microsoft.KeyVault' -and $current.keyVaultProperties.keyVersion -ne $keyVersion) {
    throw 'The active CMK version differs from the dedicated key; rotation requires an explicit separate update.'
}

$roleName = 'Key Vault Crypto Service Encryption User'
$roles = @(az role assignment list --subscription "$subscription" --scope $vaultId --only-show-errors -o json |
    ConvertFrom-Json | Where-Object {
        $_.principalId -eq $account.identity.principalId -and $_.roleDefinitionName -eq $roleName -and $_.scope -eq $vaultId
    })
if (-not $roles) {
    az role assignment create --subscription "$subscription" --scope $vaultId `
        --assignee-object-id $account.identity.principalId --assignee-principal-type ServicePrincipal `
        --role $roleName --only-show-errors -o none
    Write-Host 'Waiting 60 seconds for the new Key Vault role to propagate.'
    Start-Sleep -Seconds 60
}
$encryption = @{
    keySource = 'Microsoft.KeyVault'
    keyVaultProperties = @{ keyVaultUri = $vaultUri; keyName = $keyName; keyVersion = $keyVersion }
}
if ($current.keySource -ne 'Microsoft.KeyVault') {
    Invoke-RestMethod -Method Patch -Uri "https://management.azure.com$($account.id)?api-version=2024-10-01" `
        -Headers @{ Authorization = "Bearer $armToken" } -ContentType 'application/json' -TimeoutSec 90 `
        -Body (@{ properties = @{ encryption = $encryption } } | ConvertTo-Json -Depth 8 -Compress) | Out-Null
}
for ($attempt = 0; $attempt -lt 60; $attempt++) {
    $verified = Get-ArmResource $account.id '2024-10-01'
    if (-not $verified -or $verified.properties.provisioningState -in @('Failed', 'Canceled')) {
        throw 'The Foundry CMK update failed. Inspect the resource state before retrying.'
    }
    if ($verified.properties.provisioningState -eq 'Succeeded') { break }
    Start-Sleep -Seconds 5
}
$actual = $verified.properties.encryption
if ($verified.properties.provisioningState -ne 'Succeeded' -or $actual.keySource -ne 'Microsoft.KeyVault' -or
    $actual.keyVaultProperties.keyVaultUri.TrimEnd('/') -ne $vaultUri.TrimEnd('/') -or
    $actual.keyVaultProperties.keyName -ne $keyName -or $actual.keyVaultProperties.keyVersion -ne $keyVersion -or
    $actual.keyVaultProperties.identityClientId -or $verified.identity.principalId -ne $account.identity.principalId) {
    throw 'Foundry CMK verification failed. Inspect the resource state before retrying.'
}
[pscustomobject]@{
    Account = $verified.name
    ProvisioningState = $verified.properties.provisioningState
    KeySource = $actual.keySource
    KeyUri = $keyUri.AbsoluteUri
}
