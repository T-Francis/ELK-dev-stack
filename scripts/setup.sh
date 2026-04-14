#!/usr/bin/env bash
# Single responsibility: patch the kibana_system password before Kibana starts.
# ELASTIC_PASSWORD and KIBANA_PASSWORD are injected by Docker via docker-compose.yml
# — do not source .env here.
set -euo pipefail

ES_URL="http://elasticsearch:9200"

log()  { echo "[SETUP] $*"; }
ok()   { echo "[SETUP] ✅  $*"; }
fail() { echo "[SETUP] ❌  $*"; exit 1; }

log "Waiting for Elasticsearch..."
until curl -s --max-time 10 \
  -u "elastic:${ELASTIC_PASSWORD}" \
  "${ES_URL}/_cluster/health" | grep -qE '"status":"(green|yellow)"'; do
  sleep 3
done
ok "Elasticsearch ready"

log "Patching kibana_system password..."
HTTP=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
  -u "elastic:${ELASTIC_PASSWORD}" \
  -H "Content-Type: application/json" \
  "${ES_URL}/_security/user/kibana_system/_password" \
  -d "{\"password\":\"${KIBANA_PASSWORD}\"}")

[ "${HTTP}" = "200" ] || fail "Failed to patch kibana_system (HTTP ${HTTP})"
ok "kibana_system password updated — Kibana can now start"
