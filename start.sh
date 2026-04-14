#!/usr/bin/env bash
# ============================================================
#  start.sh — Elastic 8 + APM stack orchestration
# ============================================================
set -euo pipefail

DIR="$(dirname "$0")"
ES_URL="http://localhost:9200"
KB_URL="http://localhost:5601"

log()  { echo "[START] $*"; }
ok()   { echo "[START] ✅  $*"; }
fail() { echo "[START] ❌  $*"; exit 1; }

C() { curl -s --max-time 30 "$@"; }

# ── 0. Setup .env ─────────────────────────────────────────────
if [ ! -f "${DIR}/.env" ]; then
  log "No .env found — creating from .env.example..."
  cp "${DIR}/.env.example" "${DIR}/.env"
fi

source "${DIR}/.env"

# Backfill variables added to .env.example after the initial .env was created.
# For each KEY=default line in .env.example, append to .env if KEY is missing.
while IFS='=' read -r key value; do
  [[ "${key}" =~ ^#.*$ || -z "${key}" ]] && continue
  if ! grep -q "^${key}=" "${DIR}/.env"; then
    [[ -n "$(tail -c1 "${DIR}/.env")" ]] && echo "" >> "${DIR}/.env"
    echo "${key}=${value}" >> "${DIR}/.env"
    export "${key}=${value}"
    ok "Backfilled ${key} into .env"
  fi
done < "${DIR}/.env.example"

# Auto-generate ENCRYPTION_KEY if it still holds the placeholder value
if echo "${ENCRYPTION_KEY:-}" | grep -q "replace-with"; then
  NEW_KEY=$(openssl rand -hex 24 2>/dev/null \
    || tr -dc 'a-f0-9' < /dev/urandom | head -c 48)
  sed -i "s|^ENCRYPTION_KEY=.*|ENCRYPTION_KEY=${NEW_KEY}|" "${DIR}/.env"
  ENCRYPTION_KEY="${NEW_KEY}"
  ok "ENCRYPTION_KEY auto-generated"
fi

# Ask about passwords only when they are still the default
if [ "${ELASTIC_PASSWORD:-}" = "changeme" ] || [ "${KIBANA_PASSWORD:-}" = "changeme" ]; then
  echo ""
  log "Passwords are set to the default 'changeme'."
  printf "[START] Keep defaults? [Y/n] "
  read -r _answer
  if [[ "${_answer}" =~ ^[Nn] ]]; then
    printf "[START] ELASTIC_PASSWORD (leave blank to keep 'changeme'): "
    read -r _elastic
    printf "[START] KIBANA_PASSWORD  (leave blank to keep 'changeme'): "
    read -r _kibana
    if [ -n "${_elastic}" ]; then
      sed -i "s|^ELASTIC_PASSWORD=.*|ELASTIC_PASSWORD=${_elastic}|" "${DIR}/.env"
      ELASTIC_PASSWORD="${_elastic}"
    fi
    if [ -n "${_kibana}" ]; then
      sed -i "s|^KIBANA_PASSWORD=.*|KIBANA_PASSWORD=${_kibana}|" "${DIR}/.env"
      KIBANA_PASSWORD="${_kibana}"
    fi
  fi
  echo ""
fi

ok ".env ready"

# Docker Compose validates all env_file entries at startup, even for services
# not yet started. Both files must exist now; they are populated at step 11.
touch "${DIR}/.apm.env"
touch "${DIR}/.fleet.env"

# ── 1. Start Elasticsearch + setup + Kibana ──────────────────
log "Starting Elasticsearch, setup and Kibana..."
docker compose up -d elasticsearch setup kibana

log "Waiting for Kibana..."
_retries=0
until C -u "elastic:${ELASTIC_PASSWORD}" \
  "${KB_URL}/api/status" 2>/dev/null | grep -q '"level":"available"'; do
  sleep 5
  _retries=$(( _retries + 1 ))
  [ "${_retries}" -ge 72 ] && fail "Kibana did not become available after 6 min — check: docker compose logs kibana"
done
ok "Kibana ready"

# ── 2. Wait for Fleet API ────────────────────────────────────
log "Waiting for Fleet API..."
_retries=0
until C -u "elastic:${ELASTIC_PASSWORD}" \
  -H "kbn-xsrf: true" \
  "${KB_URL}/api/fleet/outputs" 2>/dev/null | grep -q '"items"'; do
  sleep 5
  _retries=$(( _retries + 1 ))
  [ "${_retries}" -ge 36 ] && fail "Fleet API did not initialise after 3 min — check: docker compose logs kibana"
done
ok "Fleet API ready"

# ── 3. Install packages ──────────────────────────────────────
for PKG in fleet_server apm; do
  STATUS=$(C -u "elastic:${ELASTIC_PASSWORD}" \
    -H "kbn-xsrf: true" \
    "${KB_URL}/api/fleet/epm/packages/${PKG}" \
    | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('item',{}).get('status',''))" 2>/dev/null || true)
  if [ "${STATUS}" != "installed" ]; then
    log "Installing package ${PKG}..."
    C -X POST \
      -u "elastic:${ELASTIC_PASSWORD}" \
      -H "Content-Type: application/json" \
      -H "kbn-xsrf: true" \
      "${KB_URL}/api/fleet/epm/packages/${PKG}" \
      -d '{"force":true}' > /dev/null
    ok "Package ${PKG} installed"
  else
    ok "Package ${PKG} already installed"
  fi
done

# ── 4. Find or create the Fleet Server policy ────────────────
# Kibana does not always create the policy automatically.
# We look for a policy with is_default_fleet_server: true
# and create one if it does not exist.
log "Looking for Fleet Server policy..."
ALL_POLICIES=$(C \
  -u "elastic:${ELASTIC_PASSWORD}" \
  -H "kbn-xsrf: true" \
  "${KB_URL}/api/fleet/agent_policies?perPage=100")

FLEET_SERVER_POLICY_ID=$(echo "${ALL_POLICIES}" | python3 -c "
import sys, json
data = json.load(sys.stdin)
items = data.get('items', [])
policy = next((i for i in items if i.get('is_default_fleet_server')), None)
print(policy['id'] if policy else '')
" 2>/dev/null || true)

if [ -z "${FLEET_SERVER_POLICY_ID}" ]; then
  log "No fleet-server policy found, creating..."
  FLEET_SERVER_POLICY_ID=$(C -X POST \
    -u "elastic:${ELASTIC_PASSWORD}" \
    -H "Content-Type: application/json" \
    -H "kbn-xsrf: true" \
    "${KB_URL}/api/fleet/agent_policies" \
    -d '{
      "name": "Fleet Server Policy",
      "namespace": "default",
      "is_default_fleet_server": true,
      "monitoring_enabled": []
    }' \
    | python3 -c "import sys,json; print(json.load(sys.stdin).get('item',{}).get('id',''))")
  [ -z "${FLEET_SERVER_POLICY_ID}" ] && fail "Could not create Fleet Server policy"
fi
ok "Fleet Server policy ready (id: ${FLEET_SERVER_POLICY_ID})"

# ── 5. Add fleet_server integration if missing ───────────────
EXISTING=$(C \
  -u "elastic:${ELASTIC_PASSWORD}" \
  -H "kbn-xsrf: true" \
  "${KB_URL}/api/fleet/package_policies?perPage=100" \
  | python3 -c "
import sys, json
data = json.load(sys.stdin)
items = data.get('items', [])
found = any(
  i.get('policy_id') == '${FLEET_SERVER_POLICY_ID}'
  and i.get('package',{}).get('name') == 'fleet_server'
  for i in items
)
print('yes' if found else '')
" 2>/dev/null || true)

if [ -z "${EXISTING}" ]; then
  log "Adding fleet_server integration..."
  FS_PKG_VERSION=$(C \
    -u "elastic:${ELASTIC_PASSWORD}" \
    -H "kbn-xsrf: true" \
    "${KB_URL}/api/fleet/epm/packages/fleet_server" \
    | python3 -c "import sys,json; print(json.load(sys.stdin).get('item',{}).get('version',''))")

  C -X POST \
    -u "elastic:${ELASTIC_PASSWORD}" \
    -H "Content-Type: application/json" \
    -H "kbn-xsrf: true" \
    "${KB_URL}/api/fleet/package_policies" \
    -d "{
      \"name\": \"fleet_server-1\",
      \"namespace\": \"default\",
      \"policy_id\": \"${FLEET_SERVER_POLICY_ID}\",
      \"package\": {\"name\": \"fleet_server\", \"version\": \"${FS_PKG_VERSION}\"},
      \"inputs\": [{\"type\": \"fleet-server\", \"enabled\": true, \"streams\": [], \"vars\": {}}]
    }" > /dev/null
  ok "fleet_server integration added"
else
  ok "fleet_server integration already present"
fi

# ── 6. Configure output and Fleet Server host ────────────────
OUTPUT_ID=$(C \
  -u "elastic:${ELASTIC_PASSWORD}" \
  -H "kbn-xsrf: true" \
  "${KB_URL}/api/fleet/outputs" \
  | python3 -c "
import sys, json
items = json.load(sys.stdin).get('items', [])
default = next((i for i in items if i.get('is_default')), None)
print(default['id'] if default else '')
" 2>/dev/null || true)

if [ -n "${OUTPUT_ID}" ]; then
  C -X PUT \
    -u "elastic:${ELASTIC_PASSWORD}" \
    -H "Content-Type: application/json" \
    -H "kbn-xsrf: true" \
    "${KB_URL}/api/fleet/outputs/${OUTPUT_ID}" \
    -d "{
      \"name\": \"default\",
      \"type\": \"elasticsearch\",
      \"hosts\": [\"http://elasticsearch:9200\"],
      \"is_default\": true,
      \"is_default_monitoring\": true
    }" > /dev/null
  ok "Elasticsearch output configured"
fi

C -X PUT \
  -u "elastic:${ELASTIC_PASSWORD}" \
  -H "Content-Type: application/json" \
  -H "kbn-xsrf: true" \
  "${KB_URL}/api/fleet/settings" \
  -d '{"fleet_server_hosts":["http://fleet-server:8220"]}' > /dev/null
ok "Fleet Server host configured"

# ── 7. Service token ──────────────────────────────────────────
log "Generating service token..."
C -X DELETE \
  -u "elastic:${ELASTIC_PASSWORD}" \
  "${ES_URL}/_security/service/elastic/fleet-server/credential/token/docker-fleet-token" \
  > /dev/null 2>&1 || true

FLEET_TOKEN=$(C -X POST \
  -u "elastic:${ELASTIC_PASSWORD}" \
  "${ES_URL}/_security/service/elastic/fleet-server/credential/token/docker-fleet-token" \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('token',{}).get('value',''))")
[ -z "${FLEET_TOKEN}" ] && fail "Could not generate service token"
ok "Service token generated"

# ── 8. Find or create the APM policy ─────────────────────────
log "Looking for APM policy..."
ALL_POLICIES=$(C \
  -u "elastic:${ELASTIC_PASSWORD}" \
  -H "kbn-xsrf: true" \
  "${KB_URL}/api/fleet/agent_policies?perPage=100")

APM_POLICY_ID=$(echo "${ALL_POLICIES}" | python3 -c "
import sys, json
items = json.load(sys.stdin).get('items', [])
policy = next((i for i in items if i.get('name') == 'APM Policy'), None)
print(policy['id'] if policy else '')
" 2>/dev/null || true)

if [ -z "${APM_POLICY_ID}" ]; then
  log "No APM Policy found, creating..."
  APM_POLICY_ID=$(C -X POST \
    -u "elastic:${ELASTIC_PASSWORD}" \
    -H "Content-Type: application/json" \
    -H "kbn-xsrf: true" \
    "${KB_URL}/api/fleet/agent_policies" \
    -d '{"name":"APM Policy","namespace":"default","monitoring_enabled":["logs","metrics"]}' \
    | python3 -c "import sys,json; print(json.load(sys.stdin).get('item',{}).get('id',''))")
  [ -z "${APM_POLICY_ID}" ] && fail "Could not create APM policy"
  ok "APM policy created (id: ${APM_POLICY_ID})"
else
  ok "APM policy already exists (id: ${APM_POLICY_ID})"
fi

# ── 9. Add APM integration if missing ────────────────────────
EXISTING_APM=$(C \
  -u "elastic:${ELASTIC_PASSWORD}" \
  -H "kbn-xsrf: true" \
  "${KB_URL}/api/fleet/package_policies?perPage=100" \
  | python3 -c "
import sys, json
items = json.load(sys.stdin).get('items', [])
found = any(
  i.get('policy_id') == '${APM_POLICY_ID}'
  and i.get('package', {}).get('name') == 'apm'
  for i in items
)
print('yes' if found else '')
" 2>/dev/null || true)

if [ -z "${EXISTING_APM}" ]; then
  log "Adding APM integration..."
  APM_PKG_VERSION=$(C \
    -u "elastic:${ELASTIC_PASSWORD}" \
    -H "kbn-xsrf: true" \
    "${KB_URL}/api/fleet/epm/packages/apm" \
    | python3 -c "import sys,json; print(json.load(sys.stdin).get('item',{}).get('version',''))")
  [ -z "${APM_PKG_VERSION}" ] && APM_PKG_VERSION="${STACK_VERSION}"

  RESULT=$(C -X POST \
    -u "elastic:${ELASTIC_PASSWORD}" \
    -H "Content-Type: application/json" \
    -H "kbn-xsrf: true" \
    "${KB_URL}/api/fleet/package_policies" \
    -d "{
      \"name\": \"apm-1\",
      \"namespace\": \"default\",
      \"policy_id\": \"${APM_POLICY_ID}\",
      \"package\": {\"name\": \"apm\", \"version\": \"${APM_PKG_VERSION}\"},
      \"inputs\": [{
        \"type\": \"apm\",
        \"enabled\": true,
        \"streams\": [],
        \"vars\": {
          \"host\":         {\"value\": \"0.0.0.0:8200\",         \"type\": \"text\"},
          \"url\":          {\"value\": \"http://apm-agent:8200\", \"type\": \"text\"},
          \"secret_token\": {\"value\": \"\",                     \"type\": \"text\"},
          \"tls_enabled\":  {\"value\": false,                    \"type\": \"bool\"}
        }
      }]
    }")
  echo "${RESULT}" | python3 -c "
import sys, json
d = json.load(sys.stdin)
if 'item' not in d:
    print('[START] ❌  APM integration rejected:', d.get('message', str(d)), file=sys.stderr)
    sys.exit(1)
" || fail "APM integration rejected by Fleet"
  ok "APM integration added"
else
  ok "APM integration already present"
fi

# ── 10. APM enrollment token ─────────────────────────────────
log "Generating APM enrollment token..."
APM_ENROLL_TOKEN=$(C -X POST \
  -u "elastic:${ELASTIC_PASSWORD}" \
  -H "Content-Type: application/json" \
  -H "kbn-xsrf: true" \
  "${KB_URL}/api/fleet/enrollment_api_keys" \
  -d "{\"policy_id\": \"${APM_POLICY_ID}\"}" \
  | python3 -c "import sys,json; print(json.load(sys.stdin).get('item',{}).get('api_key',''))")
[ -z "${APM_ENROLL_TOKEN}" ] && fail "Could not generate enrollment token"
ok "APM enrollment token generated"

# ── 11. Write .fleet.env and .apm.env ────────────────────────
# fleet-server: service token + policy ID only.
# FLEET_ENROLLMENT_TOKEN is intentionally absent: if present,
# the fleet-server agent would enroll into the APM Policy instead of the fleet-server policy.
cat > "${DIR}/.fleet.env" << EOF
# Auto-generated by start.sh — do not edit manually
FLEET_SERVER_SERVICE_TOKEN=${FLEET_TOKEN}
FLEET_SERVER_POLICY_ID=${FLEET_SERVER_POLICY_ID}
EOF

# apm-agent: enrollment token only
cat > "${DIR}/.apm.env" << EOF
# Auto-generated by start.sh — do not edit manually
FLEET_ENROLLMENT_TOKEN=${APM_ENROLL_TOKEN}
EOF
ok "Tokens written to .fleet.env and .apm.env"

# ── 12. Start Fleet Server + APM Agent ───────────────────────
log "Starting Fleet Server and APM Agent..."
docker compose up -d fleet-server apm-agent

ok "================================================"
ok " Stack started!"
ok " Kibana  : http://localhost:5601"
ok " APM     : http://localhost:8200"
ok " Login   : elastic / ${ELASTIC_PASSWORD}"
ok "================================================"