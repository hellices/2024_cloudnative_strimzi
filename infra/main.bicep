targetScope = 'subscription'

@minLength(1)
@maxLength(40)
@description('Used as suffix in resource names and as azd env tag.')
param environmentName string

@minLength(1)
@description('Azure region for the resource group + all resources.')
param location string

@secure()
@minLength(12)
@description('Initial PG flexible-server admin password (set by preprovision hook).')
param postgresAdminPassword string

@description('PG flexible-server admin login. Avoid "admin" — Azure rejects it.')
param postgresAdminUser string = 'pgadmin'

@description('Single VM-based node count. Kept small for test.')
param aksNodeCount int = 1

@description('AKS node VM size.')
param aksNodeSize string = 'Standard_D4ds_v5'

@description('PG flexible-server SKU.')
param postgresSku string = 'Standard_B2s'

@allowed([ 'Burstable', 'GeneralPurpose', 'MemoryOptimized' ])
param postgresTier string = 'Burstable'

param postgresVersion string = '16'

var tags = { 'azd-env-name': environmentName }
var rgName = 'rg-${environmentName}'

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: rgName
  location: location
  tags: tags
}

module resources 'resources.bicep' = {
  scope: rg
  name: 'resources'
  params: {
    location: location
    tags: tags
    environmentName: environmentName
    postgresAdminUser: postgresAdminUser
    postgresAdminPassword: postgresAdminPassword
    aksNodeCount: aksNodeCount
    aksNodeSize: aksNodeSize
    postgresSku: postgresSku
    postgresTier: postgresTier
    postgresVersion: postgresVersion
  }
}

output AZURE_RESOURCE_GROUP string = rg.name
output AZURE_LOCATION       string = location
output AZ_RG                string = rg.name
output AZ_LOCATION          string = location
output AZ_ACR_NAME          string = resources.outputs.acrName
output AZ_ACR_LOGIN_SERVER  string = resources.outputs.acrLoginServer
output AZ_AKS_NAME          string = resources.outputs.aksName
output AZ_PG_SERVER_NAME    string = resources.outputs.pgServerName
output AZ_PG_FQDN           string = resources.outputs.pgFqdn
output AZ_PG_ADMIN_USER     string = postgresAdminUser
