#!/usr/bin/env bash
# Engangsoppsett for containerapps-demo: ressursgruppe, app-registrering med
# OIDC-føderasjon mot GitHub Actions, og roller til GitHub-identiteten.
# Idempotent - trygt å kjøre flere ganger.
set -euo pipefail

REPO_SUBJECT="repo:runebalstad/containerapps-demo:ref:refs/heads/main"
APP_NAME="gha-containerapps-demo"
RG="rg-myapi"
LOCATION="norwayeast"

if ! az account show &>/dev/null; then
  echo "✗ Ikke innlogget i Azure CLI - kjør 'az login' først." >&2
  exit 1
fi

echo "▸ Registrerer ressursleverandører (async, tar noen minutter i bakgrunnen)"
for p in Microsoft.App Microsoft.ContainerRegistry Microsoft.KeyVault Microsoft.OperationalInsights Microsoft.ManagedIdentity; do
  az provider register --namespace "$p" --only-show-errors &
done

echo "▸ Oppretter ressursgruppe $RG ($LOCATION)"
az group create -n "$RG" -l "$LOCATION" --only-show-errors >/dev/null
RG_ID=$(az group show -n "$RG" --query id -o tsv)

SUBSCRIPTION_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)

echo "▸ Finner/oppretter app-registrering '$APP_NAME'"
appId=$(az ad app list --display-name "$APP_NAME" --query "[0].appId" -o tsv || true)
if [ -z "$appId" ]; then
  appId=$(az ad app create --display-name "$APP_NAME" --query appId -o tsv)
  echo "▸ Oppretter service principal"
  az ad sp create --id "$appId" --only-show-errors >/dev/null
  echo "▸ Legger til OIDC-føderasjon ($REPO_SUBJECT)"
  az ad app federated-credential create --id "$appId" --parameters "{
    \"name\": \"gha-main\",
    \"issuer\": \"https://token.actions.githubusercontent.com\",
    \"subject\": \"$REPO_SUBJECT\",
    \"audiences\": [\"api://AzureADTokenExchange\"]
  }" --only-show-errors >/dev/null
else
  echo "  (fant eksisterende app - gjenbruker)"
fi

echo "▸ Tilordner roller til GitHub-identiteten på $RG"
for role in Contributor "User Access Administrator" "Key Vault Secrets Officer" AcrPush; do
  az role assignment create --assignee "$appId" --role "$role" --scope "$RG_ID" --only-show-errors 2>/dev/null || true
done

echo ""
echo "==================================================="
echo "✗ KLART! Lim de tre linjene under til assistenten:"
echo "==================================================="
echo "AZURE_SUBSCRIPTION_ID=$SUBSCRIPTION_ID"
echo "AZURE_TENANT_ID=$TENANT_ID"
echo "AZURE_CLIENT_ID=$appId"
echo "==================================================="
