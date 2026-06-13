@description('Region.')
param location string

@description('azd env tags.')
param tags object

param environmentName string

param postgresAdminUser string

@secure()
param postgresAdminPassword string

param aksNodeCount int
param aksNodeSize string
param postgresSku string
param postgresTier string
param postgresVersion string

// 13-char hex suffix for globally-unique names (ACR, PG).
var suffix = uniqueString(resourceGroup().id)

// --------------------------------------------------------------------------
// Container Registry — push target for Strimzi Kafka Connect Build.
// --------------------------------------------------------------------------
resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: 'acr${suffix}'
  location: location
  tags: tags
  sku: { name: 'Basic' }
  properties: {
    adminUserEnabled: true
  }
}

// --------------------------------------------------------------------------
// AKS — VirtualMachines-type node pool. The MCAPS subscription has a buggy
// Deny policy on VMSS sku.capacity (empty() on Integer), so VMSS-based AKS
// fails at create time. VM-based agent pools sidestep that policy entirely.
// --------------------------------------------------------------------------
resource aks 'Microsoft.ContainerService/managedClusters@2024-09-02-preview' = {
  name: 'aks-${environmentName}'
  location: location
  tags: tags
  identity: { type: 'SystemAssigned' }
  sku: { name: 'Base', tier: 'Free' }
  properties: {
    dnsPrefix: 'aks-${environmentName}'
    enableRBAC: true
    agentPoolProfiles: [
      {
        name: 'nodepool1'
        mode: 'System'
        osType: 'Linux'
        osSKU: 'Ubuntu'
        type: 'VirtualMachines'
        virtualMachinesProfile: {
          scale: {
            manual: [
              {
                sizes: [ aksNodeSize ]
                count: aksNodeCount
              }
            ]
          }
        }
      }
    ]
    networkProfile: {
      networkPlugin: 'azure'
      loadBalancerSku: 'standard'
    }
  }
}

// Allow AKS kubelet to pull from the attached ACR.
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'
resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(acr.id, aks.id, acrPullRoleId)
  scope: acr
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    principalId: aks.properties.identityProfile.kubeletidentity.objectId
    principalType: 'ServicePrincipal'
  }
}

// --------------------------------------------------------------------------
// PostgreSQL Flexible Server — Debezium pgoutput source + ODD Platform meta.
// --------------------------------------------------------------------------
resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: 'pg-${environmentName}-${suffix}'
  location: location
  tags: tags
  sku: {
    name: postgresSku
    tier: postgresTier
  }
  properties: {
    version: postgresVersion
    administratorLogin: postgresAdminUser
    administratorLoginPassword: postgresAdminPassword
    storage: { storageSizeGB: 32 }
    backup: { backupRetentionDays: 7, geoRedundantBackup: 'Disabled' }
    highAvailability: { mode: 'Disabled' }
    network: { publicNetworkAccess: 'Enabled' }
  }
}

// Debezium pgoutput requires wal_level=LOGICAL + room for replication slots.
// These three parameters are chained so dependent restarts apply in order.
resource pgWalLevel 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: pg
  name: 'wal_level'
  properties: { value: 'LOGICAL', source: 'user-override' }
}
resource pgMaxSlots 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: pg
  name: 'max_replication_slots'
  properties: { value: '10', source: 'user-override' }
  dependsOn: [ pgWalLevel ]
}
resource pgMaxSenders 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: pg
  name: 'max_wal_senders'
  properties: { value: '10', source: 'user-override' }
  dependsOn: [ pgMaxSlots ]
}

// ODD Platform Flyway migration V0_0_67 runs `CREATE EXTENSION intarray`.
// Azure PG requires the extension to be on the `azure.extensions` allow-list.
resource pgExtensions 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: pg
  name: 'azure.extensions'
  properties: { value: 'INTARRAY', source: 'user-override' }
  dependsOn: [ pgMaxSenders ]
}

// Test-only public access. Replace with VNet integration for production.
resource fwAll 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2024-08-01' = {
  parent: pg
  name: 'allow-all-test'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress:   '255.255.255.255'
  }
}

resource dbOdd 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: pg
  name: 'odd-platform'
  properties: { charset: 'UTF8', collation: 'en_US.utf8' }
}
resource dbSource 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: pg
  name: 'source'
  properties: { charset: 'UTF8', collation: 'en_US.utf8' }
}

output acrName         string = acr.name
output acrLoginServer  string = acr.properties.loginServer
output aksName         string = aks.name
output pgServerName    string = pg.name
output pgFqdn          string = pg.properties.fullyQualifiedDomainName
