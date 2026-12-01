#!/usr/bin/env python3
"""
deploy/alerting/sync_rules.py — Declarative SigNoz alert sync (channels + rules).

Runs in-cluster as the argus-alert-sync Job (or locally against a port-forward).
Idempotent: channels/rules are created or updated by name; rules labelled
managed_by=argus-sync that are no longer in the rules file are deleted.

Env:
  SIGNOZ_HOST            default http://signoz.argus-system.svc.cluster.local:8080
  SIGNOZ_ADMIN_EMAIL     SigNoz admin (root user in real envs)
  SIGNOZ_ADMIN_PASSWORD
  RULES_PATH             rules JSON ({"rules": [...]})
  TEAMS_WEBHOOK_URL      Teams Workflows webhook; empty = no Teams channel
  ALERT_EMAILS           comma-separated recipients; empty = no email channel
  WAIT_SECONDS           wait for SigNoz API (default 600)
  TEST_CHANNELS          1 = send a test notification through each channel
"""
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SIGNOZ_HOST = os.environ.get("SIGNOZ_HOST", "http://signoz.argus-system.svc.cluster.local:8080").rstrip("/")
ADMIN_EMAIL = os.environ.get("SIGNOZ_ADMIN_EMAIL", "admin@argus.internal")
ADMIN_PASSWORD = os.environ.get("SIGNOZ_ADMIN_PASSWORD", "ArgusAdminPassword123!")
RULES_PATH = os.environ.get("RULES_PATH", "/tmp/alerting/rules.json")
TEAMS_URL = os.environ.get("TEAMS_WEBHOOK_URL", "").strip()
EMAILS = [e.strip() for e in os.environ.get("ALERT_EMAILS", "").split(",") if e.strip()]
WAIT_SECONDS = int(os.environ.get("WAIT_SECONDS", "600"))
TEST_CHANNELS = os.environ.get("TEST_CHANNELS", "") == "1"
MANAGED = ("managed_by", "argus-sync")
TEAMS, EMAIL = "argus-teams", "argus-email"


def request(path, method="GET", data=None, token=None, timeout=60):
    """Retry while SigNoz's per-org alertmanager is still starting (fresh install)."""
    deadline = time.time() + 180
    while True:
        try:
            return _request(path, method, data, token, timeout)
        except urllib.error.HTTPError as e:
            if getattr(e, "argus_body", "").find("alertmanager_not_found") < 0 or time.time() > deadline:
                raise
            print(f"alertmanager not ready, retrying {method} {path}", file=sys.stderr)
            time.sleep(10)


def _request(path, method="GET", data=None, token=None, timeout=60):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    body = json.dumps(data).encode() if data is not None else None
    req = urllib.request.Request(SIGNOZ_HOST + path, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            content = resp.read().decode()
            return json.loads(content) if content.strip() else {}
    except urllib.error.HTTPError as e:
        # never echo the request body: it may hold the webhook URL / password
        e.argus_body = e.read().decode()
        print(f"HTTP {e.code} on {method} {path}: {e.argus_body[:500]}", file=sys.stderr)
        raise


def wait_ready():
    deadline = time.time() + WAIT_SECONDS
    while True:
        try:
            request("/api/v1/version", timeout=5)
            return
        except Exception:  # noqa: BLE001 - any failure means not ready yet
            if time.time() > deadline:
                sys.exit(f"SigNoz not reachable at {SIGNOZ_HOST} after {WAIT_SECONDS}s")
            time.sleep(5)


def login():
    ctx = request(f"/api/v2/sessions/context?email={urllib.parse.quote(ADMIN_EMAIL)}")
    orgs = ctx.get("data", {}).get("orgs", [])
    if not orgs:
        sys.exit("no SigNoz org for admin email (root user not created?)")
    resp = request("/api/v2/sessions/email_password", "POST",
                   {"email": ADMIN_EMAIL, "password": ADMIN_PASSWORD, "orgId": orgs[0]["id"]})
    token = resp.get("data", {}).get("accessToken")
    if not token:
        sys.exit("login failed")
    return token


def sync_channels(token):
    want = {}
    if TEAMS_URL:
        want[TEAMS] = {"name": TEAMS, "msteamsv2_configs": [{"webhook_url": TEAMS_URL, "send_resolved": True}]}
    if EMAILS:
        want[EMAIL] = {"name": EMAIL, "email_configs": [{"to": ",".join(EMAILS), "send_resolved": True}]}
    existing = {c.get("name"): c for c in request("/api/v1/channels", token=token).get("data", []) or []}
    for name, payload in want.items():
        if name in existing:
            request(f"/api/v1/channels/{existing[name]['id']}", "PUT", payload, token)
            print(f"channel {name}: updated")
        else:
            request("/api/v1/channels", "POST", payload, token)
            print(f"channel {name}: created")
        if TEST_CHANNELS:
            request("/api/v1/channels/test", "POST", payload, token)
            print(f"channel {name}: test notification sent")
    for name in (TEAMS, EMAIL):
        if name in existing and name not in want:
            request(f"/api/v1/channels/{existing[name]['id']}", "DELETE", token=token)
            print(f"channel {name}: deleted (not configured)")
    return set(want)


def sync_rules(token, channels):
    with open(RULES_PATH) as f:
        rules = json.load(f).get("rules", [])
    for r in rules:  # route only to channels that exist in this env
        for t in r.get("condition", {}).get("thresholds", {}).get("spec", []):
            t["channels"] = [c for c in t.get("channels", []) if c in channels]
        r.setdefault("labels", {})[MANAGED[0]] = MANAGED[1]
    data = request("/api/v2/rules", token=token).get("data", [])
    existing = data if isinstance(data, list) else data.get("rules", [])
    by_name = {r.get("alert"): r for r in existing}
    for r in rules:
        name = r["alert"]
        if name in by_name:
            request(f"/api/v2/rules/{by_name[name]['id']}", "PUT", r, token)
            print(f"rule {name}: updated")
        else:
            request("/api/v2/rules", "POST", r, token)
            print(f"rule {name}: created")
    wanted = {r["alert"] for r in rules}
    for name, r in by_name.items():
        if (r.get("labels") or {}).get(MANAGED[0]) == MANAGED[1] and name not in wanted:
            request(f"/api/v2/rules/{r['id']}", "DELETE", token=token)
            print(f"rule {name}: deleted (removed from pack)")
    return len(rules)


def main():
    wait_ready()
    token = login()
    channels = sync_channels(token)
    n = sync_rules(token, channels)
    print(f"SUCCESS: {n} rules, channels={sorted(channels) or 'none'}")


if __name__ == "__main__":
    main()
