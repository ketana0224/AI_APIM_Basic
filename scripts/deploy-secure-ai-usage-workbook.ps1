param(
    [string]$ResourceGroup = 'rg-ketana-test',
    [string]$ApimName = 'apim-llm-audit-bc3735c06ac9',
    [string]$WorkspaceName = 'law-llm-audit-bc3735c06ac9'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$apimId = az apim show -g $ResourceGroup -n $ApimName --query id -o tsv --only-show-errors
$workspace = az monitor log-analytics workspace show -g $ResourceGroup -n $WorkspaceName -o json --only-show-errors | ConvertFrom-Json
$query = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'secure-ai-usage.kql') -Raw).Replace('__APIM_RESOURCE_ID__', $apimId)
$notebook = @{
    version = 'Notebook/1.0'
    items = @(
        @{
            type = 3
            name = 'secure-ai-usage'
            content = @{
                version = 'KqlItem/1.0'
                title = '過去 7 日間の利用者・アプリ・モデル別利用量'
                query = $query
                queryType = 0
                resourceType = 'microsoft.operationalinsights/workspaces'
                crossComponentResources = @($workspace.id)
                timeContext = @{ durationMs = 604800000 }
                visualization = 'table'
            }
        }
    )
}
$workbookId = $workspace.id.Split('/providers/')[0] + '/providers/Microsoft.Insights/workbooks/fe43818c-b2d0-463c-be62-9f61a742dcc1'
$body = @{
    location = $workspace.location
    kind = 'shared'
    properties = @{
        displayName = 'Secure Azure OpenAI Usage'
        category = 'workbook'
        sourceId = $workspace.id
        serializedData = ($notebook | ConvertTo-Json -Depth 12 -Compress)
    }
}
$token = az account get-access-token --resource 'https://management.azure.com/' --query accessToken -o tsv --only-show-errors
$workbook = Invoke-RestMethod -Method Put -Uri "https://management.azure.com${workbookId}?api-version=2022-04-01" `
    -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json; charset=utf-8' `
    -Body ($body | ConvertTo-Json -Depth 12 -Compress)
Write-Output "https://portal.azure.com/#resource$($workbook.id)/overview"
