# FastAPI i Azure Container Apps med Key Vault — passordløs deploy fra GitHub

Enkel **FastAPI**-tjeneste, pakket i **Docker**, rullet ut automatisk til **Azure Container Apps** med **GitHub Actions** og **Bicep**. Appen leser en hemmelighet fra **Azure Key Vault** med **managed identity** (RBAC).

**Ingen secrets lagres verken i GitHub eller i containeren.** Alt autentiseres med kortlivede tokens og managed identity.

**Live-demo:** <https://myapi-app.orangerock-c1fc1de7.norwayeast.azurecontainerapps.io> — `/`, `/healthz` og `/secret` svarer direkte mot Azure.

![Deploy](https://github.com/runebalstad/containerapps-demo/actions/workflows/deploy.yml/badge.svg)

## Arkitektur

```mermaid
flowchart TB
    DEV(["git push main"]) --> GHA["GitHub Actions<br/>OIDC-innlogging, ingen lagrede secrets"]

    subgraph AZ["Azure – én ressursgruppe"]
        ACR["Azure Container Registry"]
        APP["Container App<br/>FastAPI, skalerer 0–3 replikaer"]
        KV[("Key Vault<br/>RBAC-modus")]
        LA["Log Analytics"]
    end

    GHA -->|"1. Bicep: oppretter ACR"| ACR
    GHA -->|"2. docker build & push<br/>tag = git-sha"| ACR
    GHA -->|"3. Bicep: infra + app"| APP
    APP -->|"trekker bilde (AcrPull-rollen)"| ACR
    APP -->|"leser hemmelighet med<br/>managed identity (Secrets User)"| KV
    APP -->|"container-logger (30 dager)"| LA
```

- **`GET /`** – status med app-info · **`GET /healthz`** – liveness/readiness-probe · **`GET /secret`** – henter hemmeligheten fra Key Vault ved kjøretid
- Alle ressurser beskrives i Bicep (`infra/`) og er idempotente — samme mal gir samme resultat hver gang.

## Hvorfor passordløs OIDC + managed identity — og ikke API-nøkler?

| | API-nøkkel / client secret | OIDC + managed identity (dette repoet) |
|---|---|---|
| **Lagring** | Secret kopieres inn i GitHub Secrets og app-miljøet | Ingen secrets noe sted |
| **Levetid** | Utløper (eller verre: gjelder i årevis), må roteres manuelt | Kortlivede tokens (~1 time) utstedes per kjøring |
| **Lekkasjeskade** | En lekket nøkkel gir tilgang til lenge, og gjenbrukes overalt | Tokenet kan bare utstedes av GitHub for *akkurat dette repoet + branch* (føderasjon), og dør raskt |
| **Tilbaketrekking** | Rotasjon i flere systemer | Slett én føderasjon → klart |
| **I appen** | API-nøkkel som miljøvariabel i containeren | Managed identity: Azure roterer credentials automatisk — ingen nøkler appen kan lekke |

Konkret:

- **CI/CD (GitHub → Azure):** workflowet oppretter ingen lagrede credentials. `azure/login@v2` bytter et signert JWT fra GitHub mot Entra ID via OIDC-føderasjon (`repo:runebalstad/containerapps-demo:ref:refs/heads/main`). En angriper med lekket Actions-logg får maksimalt et token som allerede er utløpt.
- **Kjøretid (Container App → Key Vault/ACR):** appens user-assigned managed identity har kun **Key Vault Secrets User** (les) og **AcrPull** (trekk bilde). Koden bruker `DefaultAzureCredential`, som fungerer uendret lokalt (via `az login`) og i Azure — ingen nøkler i koden, i konfig eller i image.
- **Resultat:** mindre angrepsflate, null nøkkelrotasjon, full sporbarhet i Entra ID sign-in logs.

## Hvorfor Container Apps – og ikke App Service eller AKS?

Appen er en containerisert API med sparsom trafikk. Valget står mellom tre managed-alternativer, og forskjellen kjenner man både i regningen og i driftsbyrden:

| | App Service | AKS | **Container Apps** ✅ |
|---|---|---|---|
| **Skalering** | Autoscale, men aldri ned til null | KEDA/Cluster Autoscaler — men nodene faktureres 24/7 uansett trafikk | **Scale-to-zero med KEDA — 0 replikaer = 0 krone** |
| **Fakturering** | Per instans, alltid på | Per node-pool, alltid på | **Per sekund CPU/minne, forbruksbasert** |
| **Driftsansvar** | Lavt, men container-støtten er andreklasses | Høyest: noder, oppgraderinger, nettverk, RBAC | **Lavt: managed plattform, ingen noder å drifte** |
| **Kubernetes-APIer** | Nei | Ja, full kontroll | De viktigste delene (KEDA-skalering, ingress, sidecars/Dapr) uten klusterdrift |
| **Observability** | App Insights-kobling | Sett opp selv | **Container-logger flyter automatisk til Log Analytics** (se «Overvåking») |
| **Passer for** | Tradisjonelle webapper/kode-first (.NET, Node, PHP) | Store mikrofontsett med full kontroll | **Container-API-er, demoer, portefølje-prosjekter** |

Konkret for denne appen:

- **AKS er overkill.** Én FastAPI-prosess trenger ikke et Kubernetes-kluster. Node-poolen ville fakturert døgnet rundt selv med 0 requests — det motsatte av demoens «0 krone når ingen kaller»-mål, og driftsbyrden (oppgraderinger, nettverk, RBAC) gir ingen verdi her.
- **App Service kan ikke skalere til null.** Laveste instans faktureres kontinuerlig, og containere der er en avlegger: ingen sidecars/Dapr, grovere skalerings- og konfigurasjonsmodell, og mindre direkte tilgang til plattformens Kubernetes-inspirerte primitiver.
- **Container Apps treffer hull i midten.** Samme container-image og K8s-inspirerte plattform som AKS, men med forbrukstowning og null klusterdrift. Prisen er kaldstart på noen sekunder ved første request etter inaktivitet — en akseptabel avveining for en demo med sporadisk trafikk.

## Kjøre lokalt

```bash
git clone https://github.com/runebalstad/containerapps-demo.git
cd containerapps-demo

# 1) Direkte med Python
python3 -m venv .venv && source .venv/bin/activate
pip install -r app/requirements.txt
uvicorn app.main:app --reload
# → http://localhost:8000

# 2) Eller i Docker
docker build -t demo-api .
docker run -p 8000:8000 demo-api
```

```bash
curl localhost:8000/         # {"status":"ok",...}
curl localhost:8000/healthz  # {"healthy":true}
curl localhost:8000/secret   # 503 lokalt uten vault — se nedenfor
```

Vil du teste `/secret` mot et ekte vault lokalt:

```bash
export KEY_VAULT_URI="https://<vault-navn>.vault.azure.net/"
az login   # DefaultAzureCredential bruker CLI-credentialet ditt
# gi deg selv rolle Key Vault Secrets User på vault-en
```

## Kostnad og drift

- **Skalerer til null.** Container App-en kjører med `minReplicas: 0, maxReplicas: 3` på Consumption-plan: **0 instanser = 0 krone** når ingen kaller appen. Første request etter inaktivitet gir en kaldstart på noen sekunder, deretter er den varm. Dette gjør løsningen nesten gratis å ha stående som demo/portefølje-prosjekt.
- **Betal per bruk.** ACR Basic (0,1 kr/dag-orden), Log Analytics med 30 dagers retention, Container Apps faktureres per sekund CPU/minne forbruk.
- **Overvåking innebygd.** Container-logger flyter automatisk til Log Analytics via Container Apps-miljøet. Se seksjonen nedenfor.
- **Rydding er én kommando:** `az group delete -n rg-myapi --yes --no-wait` sletter alt.

### Overvåking med Log Analytics

Etter første deploy kan du se live logger i Azure Portal: **Container App → Logs (eller Log stream)**. Lagre et skjermbilde av spørringen og resultatet som `docs/screenshots/log-analytics.png` (bildet nedenfor lastes da automatisk inn):

![Log Analytics — container-logger](docs/screenshots/log-analytics.png)

KQL-spørringer som viser drift og kostnad i praksis:

```kusto
// Live stdout/stderr fra containeren
ContainerAppConsoleLogs_CL
| where ContainerAppName_s == "myapi-app"
| project TimeGenerated, Log_s
| order by TimeGenerated desc
| limit 50
```

```kusto
// Skaleringshendelser – bevis på scale-to-zero i drift
ContainerAppSystemLogs_CL
| where ContainerAppName_s == "myapi-app"
| project TimeGenerated, Log_s
| order by TimeGenerated desc
| limit 20
```

## Sette opp deployen (engangs)

> Alle kommandoene nedenfor krever `az login` og tilgang til et abonnement. Bytt `DIN-ORG/DIN-REPO` hvis du forker til eget repo.

```bash
az login
SUBSCRIPTION_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)
RG=rg-myapi
LOCATION=norwayeast
az group create -n $RG -l $LOCATION
RG_ID=$(az group show -n $RG --query id -o tsv)
```

### 1. OIDC-føderasjon mellom GitHub og Entra ID

```bash
appId=$(az ad app create --display-name "gha-containerapps-demo" --query appId -o tsv)
az ad sp create --id "$appId"

az ad app federated-credential create --id "$appId" --parameters '{
  "name": "gha-main",
  "issuer": "https://token.actions.githubusercontent.com",
  "subject": "repo:runebalstad/containerapps-demo:ref:refs/heads/main",
  "audiences": ["api://AzureADTokenExchange"]
}'
```

### 2. Roller til GitHub-identiteten (på ressursgruppen)

```bash
az role assignment create --assignee "$appId" --role "Contributor"               --scope "$RG_ID"
az role assignment create --assignee "$appId" --role "User Access Administrator" --scope "$RG_ID"  # Bicep oppretter rolletilordninger
az role assignment create --assignee "$appId" --role "Key Vault Secrets Officer" --scope "$RG_ID"  # Bicep oppretter demo-hemmeligheten
az role assignment create --assignee "$appId" --role "AcrPush"                   --scope "$RG_ID"  # Workflow pusher bilder
```

### 3. Repo-variabler i GitHub

Settings → Secrets and variables → Actions → **Variables** (ingen secrets trengs):

| Variabel | Verdi |
|---|---|
| `AZURE_SUBSCRIPTION_ID` | `$SUBSCRIPTION_ID` |
| `AZURE_TENANT_ID` | `$TENANT_ID` |
| `AZURE_CLIENT_ID` | `$appId` |
| `RESOURCE_GROUP` | `rg-myapi` |
| `LOCATION` | `norwayeast` |
| `APP_NAME` | `myapi` (små bokstaver, start med bokstav) |
| `CREATE_DEMO_SECRET` | `true` (valgfri; `false` = Bicep oppretter ikke hemmeligheten) |

### 4. Deploy og verifisere

Push til `main` (eller **Run workflow** manuelt). Første kjøring tar ~10 min. App-URL skrives ut i jobbloggen:

```bash
curl https://<fqdn>/         # {"status":"ok",...}
curl https://<fqdn>/healthz  # {"healthy":true}
curl https://<fqdn>/secret   # hemmeligheten hentet fra Key Vault
```

### 5. Rotere hemmeligheter

```bash
az keyvault secret set --vault-name <kv-navn> --name demo-secret --value "ny-verdi"
az containerapp revision restart -g $RG --name myapi-app
```

Container Apps henter Key Vault-verdien når en revisjon starter; med `minReplicas: 0` hentes den på nytt ved neste kaldstart.

## Filstruktur

```
containerapps-demo/
├── app/
│   ├── main.py           # FastAPI: /, /healthz, /secret
│   └── requirements.txt
├── infra/
│   ├── acr.bicep         # Container Registry
│   └── main.bicep        # Log Analytics, miljø, Key Vault, identitet, Container App
├── docs/screenshots/     # Log Analytics-skjermbilder (se README-overvåking)
├── .github/workflows/
│   └── deploy.yml        # Bygger og deployer ved push til main
├── Dockerfile
└── README.md
```

## Feilsøking

| Symptom | Årsak / løsning |
|---|---|
| 403 fra `/secret` | Rolletilordning til managed identity tar noen minutter — vent, evt. `az containerapp revision restart` |
| Første deploy feiler på hemmeligheten | GitHub-appen mangler **Key Vault Secrets Officer** på ressursgruppen |
| Deploy feiler på push av bilde | GitHub-appen mangler **AcrPush** |
| "Vault already exists" (soft-deleted) | `az keyvault purge -n <navn>` eller vent på utløp av soft delete |
| Appen finner ikke bildet | Sjekk at bilde+tagg finnes i ACR og at appens identitet har **AcrPull** |

## Sikkerhetsnotater

- **OIDC**: ingen Azure-credentials lagres i GitHub; kortlivede tokens utveksles mot Entra ID via føderasjon.
- **RBAC**: vault-en bruker `enableRbacAuthorization` (ikke access policies); appens identitet får kun *les* (Secrets User).
- **Least privilege**: appens managed identity har kun AcrPull + Secrets User.
- **Non-root** Docker-bruker, liveness/readiness-prober, pinnede action-versjoner.
- `GET /secret` er offentlig for demoens skyld — fjern eller beskytt endepunktet (f.eks. Easy Auth) i produksjon.
- For produksjon: vurder privat nettverk / privat endepunkt mot Key Vault og ACR.
