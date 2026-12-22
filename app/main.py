"""Enkel web-API som demonstrerer Key Vault-integrasjon i Azure Container Apps.

Endepunkter:
  GET /        - status med app-info
  GET /healthz - helsesjekk (brukes av liveness/readiness-probes)
  GET /secret  - henter en hemmelighet fra Key Vault via managed identity
"""
import logging
import os

from azure.identity import DefaultAzureCredential
from azure.keyvault.secrets import SecretClient
from fastapi import FastAPI, HTTPException

logging.basicConfig(
    level=os.getenv("LOG_LEVEL", "INFO"),
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
)
log = logging.getLogger("demoapi")

KEY_VAULT_URI = os.getenv("KEY_VAULT_URI", "").rstrip("/")
SECRET_NAME = os.getenv("SECRET_NAME", "demo-secret")

# DefaultAzureCredential fungerer både lokalt (az login) og i Azure
# (managed identity - AZURE_CLIENT_ID peker ut den user-assigned identiteten).
credential = DefaultAzureCredential()

secret_client: SecretClient | None = None
if KEY_VAULT_URI:
    secret_client = SecretClient(vault_url=KEY_VAULT_URI, credential=credential)
else:
    log.warning("KEY_VAULT_URI er ikke satt - /secret vil svare 503.")

app = FastAPI(title="Demo-API", version="1.0.0")


@app.get("/")
def root() -> dict:
    return {
        "status": "ok",
        "service": "demo-api",
        "key_vault": KEY_VAULT_URI or None,
        "secret_name": SECRET_NAME if secret_client else None,
    }


@app.get("/healthz")
def healthz() -> dict:
    return {"healthy": True}


@app.get("/secret")
def get_secret() -> dict:
    """Henter hemmeligheten fra Key Vault med appens managed identity."""
    if secret_client is None:
        raise HTTPException(status_code=503, detail="KEY_VAULT_URI er ikke konfigurert")
    try:
        secret = secret_client.get_secret(SECRET_NAME)
    except Exception as exc:
        log.exception("Klarte ikke hente '%s' fra Key Vault", SECRET_NAME)
        raise HTTPException(status_code=502, detail=f"Key Vault-feil: {exc}") from exc
    return {"name": secret.name, "value": secret.value}
