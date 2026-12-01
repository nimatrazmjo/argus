#!/usr/bin/env bash
# scripts/test-auth-flow.sh — Okta-gate login flow, no k8s / no Okta.
#
# Keycloak (chart image) imports the chart-rendered `argus` realm plus a
# `fake-okta` realm acting as the SAML IdP. oauth2-proxy runs with the chart's
# rendered args; it also stands in for the ingress (/auth/ -> Keycloak) and the
# SigNoz upstream is static 200. A scripted browser then checks:
#   - no session          -> redirected to Keycloak, upstream not reached
#   - alice (allowed grp) -> SAML round trip -> 200 from upstream
#   - bob (other group)   -> 403 at oauth2-proxy
# Needs: helm, docker, python3, awk.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
val() { awk -v k="$1:" '$1==k{print $2; exit}' "$ROOT/charts/argus/values.yaml"; }
KC_IMG="$(val image | head -1)"; KC_IMG="$(awk '/keycloak:/{f=1} f&&/image:/{print $2; exit}' "$ROOT/charts/argus/values.yaml")"
OP_IMG="$(awk '/oauth2Proxy:/{f=1} f&&/image:/{print $2; exit}' "$ROOT/charts/argus/values.yaml")"
PORT="${AUTH_TEST_PORT:-14180}"; PUB="http://127.0.0.1:$PORT"
NS=argus-system; KC_ALIAS="argus-keycloak.$NS.svc.cluster.local"
NET="argus-auth-$$"; KC="argus-auth-kc-$$"; OP="argus-auth-op-$$"
WORK="$(mktemp -d -t argus-auth.XXXXXX)"
cleanup() { docker rm -f "$KC" "$OP" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
[ -n "${KEEP:-}" ] || trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; [ -n "${KEEP:-}" ] || docker logs "$KC" 2>&1 | grep -E 'ERROR|WARN.*(saml|broker|import)' | tail -10 >&2; exit 1; }

# 1. render chart (okta mode)
helm template argus "$ROOT/charts/argus" -n "$NS" \
  --set sso.mode=okta --set ingress.host=127.0.0.1 --set sso.publicUrl="$PUB" \
  --set sso.okta.ssoUrl="$PUB/auth/realms/fake-okta/protocol/saml" \
  --set sso.okta.issuer="$PUB/auth/realms/fake-okta" \
  --set sso.okta.metadataUrl="http://$KC_ALIAS:8080/auth/realms/fake-okta/protocol/saml/descriptor" \
  --set 'sso.okta.allowedGroups={argus-prod-viewers}' \
  --show-only templates/auth.yaml > "$WORK/auth.yaml" 2>/dev/null || fail "render"
awk '/argus-realm.json: \|/{p=1;next} p&&/^---/{exit} p{sub(/^    /,""); print}' "$WORK/auth.yaml" > "$WORK/argus-realm.json"
python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$WORK/argus-realm.json" || fail "realm json"
cp "$ROOT/scripts/fixtures/fake-okta-realm.json" "$WORK/fake-okta-realm.json"
# oauth2-proxy args exactly as rendered (minus the SigNoz upstream)
awk '/name: oauth2-proxy$/{p=1} p&&/^          args:/{a=1;next} a&&/^          [a-z]/{exit} a&&/^            - /{sub(/^            - /,""); sub(/ +#.*/,""); print}' "$WORK/auth.yaml" \
  | grep -v '^--upstream=' > "$WORK/op.args"
grep -q -- '--allowed-group=argus-prod-viewers' "$WORK/op.args" || fail "rendered args missing allowed group"
SECRET="test-client-secret-$$"; COOKIE="0123456789abcdef0123456789abcdef"

# 2. Keycloak with both realms
docker network create "$NET" >/dev/null
docker create --name "$KC" --network "$NET" --network-alias "$KC_ALIAS" \
  -e KC_HTTP_RELATIVE_PATH=/auth -e KC_HOSTNAME="$PUB/auth" -e KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true \
  -e KC_HTTP_ENABLED=true -e KC_PROXY_HEADERS=xforwarded -e KC_HEALTH_ENABLED=true -e KC_DB=dev-file \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=argus-admin -e KC_BOOTSTRAP_ADMIN_PASSWORD=admin-pass-1 \
  -e KC_CLIENT_SECRET="$SECRET" \
  -e ARGUS_SP_ENTITY_ID="$PUB/auth/realms/argus" -e ARGUS_SP_ACS_URL="$PUB/auth/realms/argus/broker/okta/endpoint" \
  "$KC_IMG" start --import-realm >/dev/null
mkdir -p "$WORK/import" && cp "$WORK/argus-realm.json" "$WORK/fake-okta-realm.json" "$WORK/import/" && chmod 755 "$WORK/import" && chmod 644 "$WORK/import/"*
docker cp "$WORK/import" "$KC:/opt/keycloak/data/import"
docker start "$KC" >/dev/null
for _ in $(seq 1 300); do
  docker logs "$KC" 2>&1 | grep -qE "Listening on:|started in" && break
  docker ps -q -f name="$KC" | grep -q . || { docker logs "$KC" 2>&1 | tail -20; fail "keycloak exited"; }
  sleep 2
done
docker logs "$KC" 2>&1 | grep -q "Realm 'argus' imported" || { docker logs "$KC" 2>&1 | grep -iE 'error|import' | tail -10; fail "argus realm not imported"; }
echo "  ok   keycloak: argus + fake-okta realms imported"

# 3. oauth2-proxy (chart args) + test-only routing: /auth/ -> Keycloak, / -> static 200
ARGS=(); while IFS= read -r a; do ARGS+=("$a"); done < "$WORK/op.args"
docker run -d --name "$OP" --network "$NET" -p "127.0.0.1:$PORT:4180" \
  -e OAUTH2_PROXY_CLIENT_SECRET="$SECRET" -e OAUTH2_PROXY_COOKIE_SECRET="$COOKIE" \
  "$OP_IMG" "${ARGS[@]}" \
  --upstream=static://200 --upstream="http://$KC_ALIAS:8080/auth/" --skip-auth-route='^/auth/' \
  --whitelist-domain="127.0.0.1:$PORT" >/dev/null
for _ in $(seq 1 30); do curl -sf "$PUB/ping" >/dev/null 2>&1 && break; sleep 1; done
curl -sf "$PUB/ping" >/dev/null || { docker logs "$OP" 2>&1 | tail -10; fail "oauth2-proxy not up"; }

# 4. assertions
code=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "$PUB/api/v1/version")
case "$code" in 302\ "$PUB"/auth/realms/argus/protocol/openid-connect/auth*) echo "  ok   no session -> redirect to Keycloak";;
  *) fail "unauthenticated request not redirected to login: $code";; esac
browse() { python3 -I "$ROOT/scripts/fixtures/browser_login.py" "$PUB/" "$1" "$2"; }
out=$(browse alice Alice-pass-1); echo "$out" | grep -q "^200 $PUB/\$" && echo "  ok   alice (allowed group) -> SigNoz upstream" || { docker logs "$OP" 2>&1 | tail -5; fail "alice: $out"; }
out=$(browse bob Bob-pass-1 2>/dev/null); echo "$out" | grep -q '^403 ' && echo "  ok   bob (not in group) -> 403" || fail "bob: $out"
oplog=$(docker logs "$OP" 2>&1); grep -q 'alice@example.gov.*GET static://200' <<<"$oplog" && echo "  ok   per-user request log" || fail "no per-user log line"
echo "PASS: okta gate (SAML broker, group gate, redirect, audit log)"
