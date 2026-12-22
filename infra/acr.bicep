@description('Prefiks som brukes i ACR-navnet')
param name string = 'myapi'

@description('Azure-region. Standard: ressursgruppens region.')
param location string = resourceGroup().location

// ACR-navn: 5-50 tegn, kun alfanumeriske tegn, globalt unikt.
var acrName = '${take(replace(replace(toLower(name), '-', ''), '_', ''), 20)}${uniqueString(resourceGroup().id)}'

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: acrName
  location: location
  sku: {
    name: 'Basic'
  }
  properties: {
    // Ingen admin-bruker; appens managed identity henter bilder med AcrPull-rollen
    adminUserEnabled: false
  }
}

output acrName string = acr.name
output loginServer string = acr.properties.loginServer
