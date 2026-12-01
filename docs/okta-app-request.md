# Okta request — Argus (observability) SAML apps

One SAML 2.0 app **per environment** (dev, staging, prod). Argus runs a
Keycloak broker that receives the SAML assertion; people never see Keycloak.

Replace `<HOST>` with the Argus host for that environment
(e.g. `argus-dev.<domain>`, `argus-staging.<domain>`, `argus.<domain>`).

## App settings

| Okta field | Value |
|---|---|
| App type | SAML 2.0 |
| Single sign-on URL (ACS) | `https://<HOST>/auth/realms/argus/broker/okta/endpoint` |
| Use this for Recipient and Destination URL | ✅ |
| Audience URI (SP Entity ID) | `https://<HOST>/auth/realms/argus` |
| Name ID format | EmailAddress |
| Application username | Email |
| Response | Signed |
| Assertion signature | Signed |
| Signature algorithm | RSA-SHA256 |
| Assertion encryption | Unencrypted (TLS end to end) |
| Single logout | Not required |

### Attribute statements (Basic name format)

| Name | Value |
|---|---|
| `email` | `user.email` |
| `firstName` | `user.firstName` |
| `lastName` | `user.lastName` |

### Group attribute statement

| Name | Filter |
|---|---|
| `groups` | Starts with `argus-<env>-` (or an exact list of the groups below) |

## Groups (assign to the app)

| Environment | Groups |
|---|---|
| dev | `argus-dev-admins`, `argus-dev-viewers` |
| staging | `argus-staging-admins`, `argus-staging-viewers` |
| prod | `argus-prod-admins`, `argus-prod-viewers` |

Only members of these groups get past the Argus gate. Names are a proposal —
any names work; send back the final ones.

## Send back to the Argus team (per environment)

1. Identity Provider Single Sign-On URL
2. Identity Provider Issuer
3. IdP metadata URL (signing certificate is read from it and auto-refreshed)
4. Final group names

These go into the deploy as `ARGUS_OKTA_SSO_URL`, `ARGUS_OKTA_ISSUER`,
`ARGUS_OKTA_METADATA_URL`, `ARGUS_OKTA_GROUPS`. None are secrets.
