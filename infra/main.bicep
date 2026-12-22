@description('Prefiks for ressursnavn. Små bokstaver, tall og bindestrek.')
param appName string = 'myapi'

@description('Full bildereferanse som skal kjøres, f.eks. minacr.azurecr.io/myapi:abc123')
param image string

@description('Navn på eksisterende Azure Container Registry (opprettes av infra/acr.bicep)')
param acrName string

@description('Navn på hemmeligheten i Key Vault')
param secretName string = 'demo-secret'

@secure()
@description('Startverdi for demo-hemmeligheten (kun brukt hvis createDemoSecret = true)')
#disable-next-line secure-parameter-default
param secretValue string = 'Endre meg med: az keyvault secret set'

@description('Sett til false hvis hemmeligheter administreres utenfor Bicep')
param createDemoSecret bool = true

param location string = resourceGroup().location

var suffix = uniqueString(resourceGroup().id)
var kvName = 'kv-${take(replace(toLower(appName), '-', ''), 8)}${suffix}'
var miName = '${appName}-identity'
var envName = '${appName}-env'
var containerAppName = '${appName}-app'
var logAnalyticsName = '${appName}-logs'

// Rolledefinisjoner slås opp ved navn av workflowet (az role definition list)
// og sendes inn som parametere - robust på tvers av abonnementer.
@description('Full ressurs-ID for rolledefinisjonen "Key Vault Secrets User" (lese secrets)')
#disable-next-line secure-secrets-in-params
param keyVaultSecretsUserRoleId string

@description('Full ressurs-ID for rolledefinisjonen "AcrPull" (hente bilder fra registry)')
param acrPullRoleId string

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: acrName
}

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2022-10-01' = {
  name: logAnalyticsName
  location: location
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
  }
}

resource managedEnvironment 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: envName
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logAnalytics.properties.customerId
        sharedKey: logAnalytics.listKeys().primarySharedKey
      }
    }
  }
}

resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: miName
  location: location
}

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: kvName
  location: location
  properties: {
    sku: {
      family: 'A'
      name: 'standard'
    }
    tenantId: subscription().tenantId
    // RBAC i stedet for access policies - identiteter får roller, ikke policyer
    enableRbacAuthorization: true
    softDeleteRetentionInDays: 7
    networkAcls: {
      defaultAction: 'Allow'
      bypass: 'AzureServices'
    }
  }
}

// Appens identitet får lov til å LESE secrets i vault-en
resource kvSecretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, appIdentity.id, 'key-vault-secrets-user')
  scope: keyVault
  properties: {
    roleDefinitionId: keyVaultSecretsUserRoleId
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Appens identitet får lov til å HENTE bilder fra ACR
resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(acr.id, appIdentity.id, 'acr-pull')
  scope: acr
  properties: {
    roleDefinitionId: acrPullRoleId
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource demoSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (createDemoSecret) {
  parent: keyVault
  name: secretName
  properties: {
    value: secretValue
  }
}

resource containerApp 'Microsoft.App/containerApps@2024-03-01' = {
  name: containerAppName
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${appIdentity.id}': {}
    }
  }
  properties: {
    managedEnvironmentId: managedEnvironment.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8000
      }
      // Med user-assigned identity må appen eksplisitt få vite hvilken
      // identitet den skal autentisere mot ACR med (trekker med AcrPull-rollen)
      registries: [
        {
          server: acr.properties.loginServer
          identity: appIdentity.id
        }
      ]
      // Hemmelighet hentes fra Key Vault med appens managed identity ved revisjonsstart
      secrets: [
        {
          name: 'kv-${secretName}'
          keyVaultUrl: '${keyVault.properties.vaultUri}secrets/${secretName}'
          identity: appIdentity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'api'
          image: image
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            {
              name: 'KEY_VAULT_URI'
              value: keyVault.properties.vaultUri
            }
            {
              name: 'SECRET_NAME'
              value: secretName
            }
            // Gjør at DefaultAzureCredential velger riktig user-assigned identitet
            {
              name: 'AZURE_CLIENT_ID'
              value: appIdentity.properties.clientId
            }
            // Samme hemmelighet injisert som miljøvariabel via Key Vault-referanse
            {
              name: 'DEMO_SECRET'
              secretRef: 'kv-${secretName}'
            }
          ]
          probes: [
            {
              type: 'Liveness'
              httpGet: {
                path: '/healthz'
                port: 8000
              }
              initialDelaySeconds: 5
              periodSeconds: 10
            }
            {
              type: 'Readiness'
              httpGet: {
                path: '/healthz'
                port: 8000
              }
              initialDelaySeconds: 5
              periodSeconds: 10
            }
          ]
        }
      ]
      // Skalerer til null når appen ikke brukes (koster ingenting)
      scale: {
        minReplicas: 0
        maxReplicas: 3
      }
    }
  }
  dependsOn: [
    kvSecretsUser
    acrPull
  ]
}

output appUrl string = 'https://${containerApp.properties.configuration.ingress.fqdn}'
output containerAppName string = containerApp.name
output keyVaultName string = keyVault.name
output managedIdentityClientId string = appIdentity.properties.clientId
