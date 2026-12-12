#requires -Version 7.0
param(
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$ApimName
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$identity = az apim show -g $ResourceGroup -n $ApimName --query identity -o json --only-show-errors | ConvertFrom-Json
$tenant = az account show --query tenantId -o tsv --only-show-errors
if (-not $identity.principalId -or $identity.tenantId -ne $tenant) {
    throw 'The APIM system-assigned identity must be in the signed-in Azure tenant.'
}

$graph = az ad sp show --id '00000003-0000-0000-c000-000000000000' -o json --only-show-errors | ConvertFrom-Json
$roles = @($graph.appRoles | Where-Object {
    $_.value -eq 'User.Read.All' -and $_.isEnabled -and $_.allowedMemberTypes -contains 'Application'
})
if ($roles.Count -ne 1) { throw 'Microsoft Graph application role User.Read.All could not be uniquely resolved.' }
$role = $roles[0]
$token = az account get-access-token --resource-type ms-graph --query accessToken -o tsv --only-show-errors
$headers = @{ Authorization = "Bearer $token" }
$url = "https://graph.microsoft.com/v1.0/servicePrincipals/$($identity.principalId)/appRoleAssignments"
$next = $url
do {
    $page = Invoke-RestMethod -Uri $next -Headers $headers -TimeoutSec 30
    if ($page.value | Where-Object { $_.resourceId -eq $graph.id -and $_.appRoleId -eq $role.id }) {
        Write-Output 'Microsoft Graph User.Read.All is already assigned to APIM.'
        return
    }
    $next = $page.'@odata.nextLink'
} while ($next)

$body = @{ principalId = $identity.principalId; resourceId = $graph.id; appRoleId = $role.id }
$assignment = Invoke-RestMethod -Method Post -Uri $url -Headers $headers -ContentType 'application/json' `
    -Body ($body | ConvertTo-Json -Compress) -TimeoutSec 30
if ($assignment.appRoleId -ne $role.id -or $assignment.principalId -ne $identity.principalId) {
    throw 'Microsoft Graph did not return the expected app role assignment.'
}
Write-Output 'Microsoft Graph User.Read.All was assigned to APIM.'
