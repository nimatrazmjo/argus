# Sending telemetry to Argus from Container Apps, App Service, Functions

Each environment has its own Argus. Apps send OpenTelemetry (OTLP) to that
environment's private endpoint over the VNet. Nothing leaves the environment.

| Setting | Value (per environment) |
|---|---|
| Endpoint (gRPC) | `http://<ARGUS_OTLP_HOST>:4319` (`https://` once TLS is enabled) |
| Endpoint (HTTP) | `http://<ARGUS_OTLP_HOST>:4320` |
| Auth header | `Authorization: Bearer <token>` — Key Vault secret `otlp-ingest-token` in the env's Argus Key Vault |
| Required resource attribute | `service.name` |

Requirements: the app is VNet-integrated in the same VNet as the AKS cluster.
Requests without the token are rejected (401). PII redaction (SSN, card numbers,
email, phone, credentials) is applied by Argus before storage; `deployment.environment`
is stamped by Argus.

## Container Apps (managed OpenTelemetry agent, per environment)

```bash
az containerapp env telemetry otlp add \
  -g <rg> -n <container-apps-env> --otlp-name argus \
  --endpoint "<ARGUS_OTLP_HOST>:4319" --insecure true \
  --headers "Authorization=Bearer <token>" \
  --enable-open-telemetry-traces true --enable-open-telemetry-logs true --enable-open-telemetry-metrics true
```
Apps then export to the agent (`OTEL_EXPORTER_OTLP_ENDPOINT` is injected).

## App Service / Functions (SDK or auto-instrumentation)

App settings (use a Key Vault reference for the token):

```
OTEL_SERVICE_NAME=<app-name>
OTEL_EXPORTER_OTLP_ENDPOINT=http://<ARGUS_OTLP_HOST>:4320
OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf
OTEL_EXPORTER_OTLP_HEADERS=Authorization=Bearer%20<token>
```

## Platform logs and metrics (no app change)

Console/app logs of App Service, Functions and Container Apps environments,
plus PostgreSQL, Redis, App Gateway WAF, Key Vault and Communication Services
logs, flow in through diagnostic settings (Terraform `diagnostic_resource_ids`).
Platform metrics (CPU, memory, DTU, requests) are read from Azure Monitor.
