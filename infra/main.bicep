targetScope = 'resourceGroup'

@description('Resource location. Use a region that supports APIM Developer, Cosmos DB Serverless, and Azure Functions Flex Consumption.')
param location string = resourceGroup().location

@description('First 12 lowercase hex characters of SHA-256 of "<subscription-id>/<resource-group-name>", matching the PowerShell scripts.')
@minLength(12)
@maxLength(12)
param pilotSuffix string

@description('Contact email for the APIM service publisher.')
@minLength(1)
param publisherEmail string

param publisherName string = 'AI API Pilot'

var apimSubnetName = 'apim'
var endpointSubnetName = 'private-endpoints'
var functionSubnetName = 'secure-memory-functions'
var cosmosDnsZoneName = 'privatelink.documents.azure.com'
var apimInboundRules = [
  { name: 'gateway-https', priority: 100, source: 'Internet', port: '443' }
  { name: 'apim-management', priority: 110, source: 'ApiManagement', port: '3443' }
  { name: 'azure-load-balancer', priority: 120, source: 'AzureLoadBalancer', port: '6390' }
]

resource apimNsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-apim-audit'
  location: location
  properties: {
    securityRules: [for rule in apimInboundRules: {
      name: rule.name
      properties: {
        access: 'Allow'
        direction: 'Inbound'
        priority: rule.priority
        protocol: 'Tcp'
        sourceAddressPrefix: rule.source
        sourcePortRange: '*'
        destinationAddressPrefix: 'VirtualNetwork'
        destinationPortRange: rule.port
      }
    }]
  }
}

resource network 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-llm-audit'
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: ['10.77.0.0/24']
    }
    subnets: [
      {
        name: apimSubnetName
        properties: {
          addressPrefix: '10.77.0.0/26'
          networkSecurityGroup: { id: apimNsg.id }
        }
      }
      {
        name: endpointSubnetName
        properties: {
          addressPrefix: '10.77.0.64/27'
          privateEndpointNetworkPolicies: 'Disabled'
        }
      }
      {
        name: functionSubnetName
        properties: {
          addressPrefix: '10.77.0.96/27'
          delegations: [
            {
              name: 'functions-flex'
              properties: { serviceName: 'Microsoft.App/environments' }
            }
          ]
        }
      }
    ]
  }
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'law-llm-audit-${pilotSuffix}'
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource apim 'Microsoft.ApiManagement/service@2024-05-01' = {
  name: 'apim-llm-audit-${pilotSuffix}'
  location: location
  sku: { name: 'Developer', capacity: 1 }
  identity: { type: 'SystemAssigned' }
  properties: {
    publisherEmail: publisherEmail
    publisherName: publisherName
    publicNetworkAccess: 'Enabled'
    virtualNetworkType: 'External'
    virtualNetworkConfiguration: {
      subnetResourceId: '${network.id}/subnets/${apimSubnetName}'
    }
  }
}

resource cosmos 'Microsoft.DocumentDB/databaseAccounts@2024-11-15' = {
  name: 'cosmos-llm-audit-${pilotSuffix}'
  location: location
  kind: 'GlobalDocumentDB'
  properties: {
    databaseAccountOfferType: 'Standard'
    capabilities: [{ name: 'EnableServerless' }]
    consistencyPolicy: { defaultConsistencyLevel: 'Session' }
    locations: [{ locationName: location, failoverPriority: 0 }]
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
  }
  resource database 'sqlDatabases' = {
    name: 'llm-audit'
    properties: {
      resource: { id: 'llm-audit' }
    }
    resource exchanges 'containers' = {
      name: 'exchanges'
      properties: {
        resource: {
          id: 'exchanges'
          partitionKey: { paths: ['/requestId'], kind: 'Hash' }
          defaultTtl: 2592000
        }
      }
    }
  }
}

resource cosmosDns 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: cosmosDnsZoneName
  location: 'global'
  resource link 'virtualNetworkLinks' = {
    name: 'vnet-llm-audit'
    location: 'global'
    properties: {
      registrationEnabled: false
      virtualNetwork: { id: network.id }
    }
  }
}

resource cosmosEndpoint 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-cosmos-llm-audit'
  location: location
  properties: {
    subnet: { id: '${network.id}/subnets/${endpointSubnetName}' }
    privateLinkServiceConnections: [
      {
        name: 'cosmos'
        properties: {
          privateLinkServiceId: cosmos.id
          groupIds: ['Sql']
        }
      }
    ]
  }
  resource zoneGroup 'privateDnsZoneGroups' = {
    name: 'default'
    properties: {
      privateDnsZoneConfigs: [
        {
          name: 'documents'
          properties: { privateDnsZoneId: cosmosDns.id }
        }
      ]
    }
  }
}

output apimName string = apim.name
output apimGatewayUrl string = apim.properties.gatewayUrl
output workspaceName string = workspace.name
output cosmosName string = cosmos.name
