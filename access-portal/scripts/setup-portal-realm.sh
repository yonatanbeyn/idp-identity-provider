#!/usr/bin/env bash
# =============================================================================
# setup-portal-realm.sh
# Creates the "aws-portal" Keycloak realm used by the self-service access portal.
# The demo realm "aws-saml" is not touched.
#
# Creates (idempotent, safe to re-run):
#   Realm        : aws-portal  (self-registration on)
#   Realm role   : portal-admin
#   OIDC client  : access-portal  (portal login + service account that edits awsRoles)
#   SAML client  : urn:amazon:webservices  (IdP-initiated SSO name: amazon-aws)
#                  mappers: RoleSessionName + AWSRole (from the awsRoles user attribute)
#   Admin user   : $PORTAL_ADMIN_USER with portal-admin
#
# Writes:
#   access-portal/.env                                  (client secret, gitignored)
#   access-portal/aws/keycloak-portal-idp-metadata.xml  (for setup-aws-provider.sh)
#
# Prerequisite: Keycloak from the root docker-compose.yml running on :8080
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORTAL_DIR="$(dirname "$SCRIPT_DIR")"

KC_URL="${KC_URL:-http://localhost:8080}"
KC_ADMIN="${KC_ADMIN:-admin}"
KC_PASS="${KC_PASS:-admin_password}"
REALM="${REALM:-aws-portal}"
PORTAL_URL="${PORTAL_URL:-http://localhost:8081}"
PORTAL_CLIENT_ID="access-portal"
AWS_CLIENT_ID="urn:amazon:webservices"
ADMIN_ROLE="portal-admin"
PORTAL_ADMIN_USER="${PORTAL_ADMIN_USER:-portaladmin}"
PORTAL_ADMIN_PASSWORD="${PORTAL_ADMIN_PASSWORD:-Admin@1234!}"
PORTAL_ADMIN_EMAIL="${PORTAL_ADMIN_EMAIL:-portaladmin@example.com}"
# true: the admin must choose a new password at first sign-in (so whoever ran
# this script never knows the real one). Set false for unattended/test setups.
PORTAL_ADMIN_TEMP_PASSWORD="${PORTAL_ADMIN_TEMP_PASSWORD:-true}"
# Keycloak SSO session: how long "Sign in to AWS" works without re-entering the password
SSO_IDLE_SECONDS="${SSO_IDLE_SECONDS:-900}"      # 15 min without activity
SSO_MAX_SECONDS="${SSO_MAX_SECONDS:-28800}"      # 8 h absolute

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $*"; }
info() { echo -e "${BLUE}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }

# json <python-expr-on-d>  — reads JSON on stdin, prints the expression
json() { python3 -c "import sys,json; d=json.load(sys.stdin); r=($1); print('' if r is None else r)"; }

# ---------------------------------------------------------------------------
# 0. Wait for Keycloak, get admin token
# ---------------------------------------------------------------------------
info "Waiting for Keycloak at ${KC_URL}..."
for i in $(seq 1 30); do
  curl -sf "${KC_URL}/health/ready" >/dev/null 2>&1 && break
  [[ $i -eq 30 ]] && die "Keycloak is not reachable. Start it with: docker compose up -d (in the project root)"
  sleep 5
done
log "Keycloak is up."

TOKEN=$(curl -sf -X POST "${KC_URL}/realms/master/protocol/openid-connect/token" \
  -d "username=${KC_ADMIN}" --data-urlencode "password=${KC_PASS}" \
  -d "grant_type=password&client_id=admin-cli" | json "d['access_token']")
[[ -n "$TOKEN" ]] || die "Could not get admin token."

# kc METHOD PATH [JSON-BODY]  — fails loudly on HTTP errors
kc() {
  local method="$1" path="$2" body="${3:-}"
  local args=(-sS -X "$method" "${KC_URL}${path}" -H "Authorization: Bearer ${TOKEN}" -w '\n%{http_code}')
  [[ -n "$body" ]] && args+=(-H "Content-Type: application/json" --data-binary "$body")
  local out code
  out=$(curl "${args[@]}")
  code="${out##*$'\n'}"; out="${out%$'\n'*}"
  if [[ "$code" -ge 400 ]]; then
    die "Keycloak ${method} ${path} → HTTP ${code}: ${out}"
  fi
  printf '%s' "$out"
}
A="/admin/realms/${REALM}"

# ---------------------------------------------------------------------------
# 1. Realm
# ---------------------------------------------------------------------------
if kc GET /admin/realms | json "'yes' if any(r['realm']=='${REALM}' for r in d) else ''" | grep -q yes; then
  warn "Realm '${REALM}' exists — updating settings."
else
  kc POST /admin/realms "{\"realm\":\"${REALM}\",\"enabled\":true}" >/dev/null
  log "Realm '${REALM}' created."
fi
kc PUT "$A" '{
  "ssoSessionIdleTimeout": '"${SSO_IDLE_SECONDS}"',
  "ssoSessionMaxLifespan": '"${SSO_MAX_SECONDS}"',
  "rememberMe": false,
  "displayName": "AWS Access Portal",
  "enabled": true,
  "sslRequired": "none",
  "registrationAllowed": true,
  "registrationEmailAsUsername": false,
  "loginWithEmailAllowed": true,
  "duplicateEmailsAllowed": false,
  "verifyEmail": false,
  "resetPasswordAllowed": false,
  "bruteForceProtected": true
}' >/dev/null
log "Realm settings applied (self-registration on, SSO idle ${SSO_IDLE_SECONDS}s / max ${SSO_MAX_SECONDS}s)."

# Unmanaged attributes: ADMIN_EDIT lets the portal's service account set awsRoles
# while users can neither see nor edit it themselves (so no self-granting).
PROFILE=$(kc GET "$A/users/profile" | python3 -c "
import sys,json; d=json.load(sys.stdin); d['unmanagedAttributePolicy']='ADMIN_EDIT'; print(json.dumps(d))")
kc PUT "$A/users/profile" "$PROFILE" >/dev/null
log "Unmanaged attributes: ADMIN_EDIT."

# VERIFY_PROFILE would otherwise interrupt SAML logins
VP=$(kc GET "$A/authentication/required-actions/VERIFY_PROFILE" | python3 -c "
import sys,json; d=json.load(sys.stdin); d['enabled']=False; d['defaultAction']=False; print(json.dumps(d))")
kc PUT "$A/authentication/required-actions/VERIFY_PROFILE" "$VP" >/dev/null
log "VERIFY_PROFILE disabled."

# ---------------------------------------------------------------------------
# 2. portal-admin realm role
# ---------------------------------------------------------------------------
if kc GET "$A/roles" | json "'yes' if any(r['name']=='${ADMIN_ROLE}' for r in d) else ''" | grep -q yes; then
  warn "Realm role '${ADMIN_ROLE}' exists."
else
  kc POST "$A/roles" "{\"name\":\"${ADMIN_ROLE}\",\"description\":\"Approves AWS access requests in the portal\"}" >/dev/null
  log "Realm role '${ADMIN_ROLE}' created."
fi

# helper: client UUID by clientId (empty if missing)
client_uuid() { kc GET "$A/clients?clientId=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=''))" "$1")" | json "d[0]['id'] if d else None"; }

# helper: ensure a protocol mapper exists on a client (by name)
ensure_mapper() {
  local uuid="$1" name="$2" body="$3"
  if kc GET "$A/clients/${uuid}/protocol-mappers/models" | json "'yes' if any(m['name']=='${name}' for m in d) else ''" | grep -q yes; then
    warn "Mapper '${name}' exists."
  else
    kc POST "$A/clients/${uuid}/protocol-mappers/models" "$body" >/dev/null
    log "Mapper '${name}' added."
  fi
}

# ---------------------------------------------------------------------------
# 3. OIDC client for the portal (+ service account)
# ---------------------------------------------------------------------------
PORTAL_UUID=$(client_uuid "$PORTAL_CLIENT_ID")
if [[ -z "$PORTAL_UUID" ]]; then
  SECRET=$(openssl rand -hex 24)
  kc POST "$A/clients" "{
    \"clientId\": \"${PORTAL_CLIENT_ID}\",
    \"name\": \"AWS Access Portal\",
    \"protocol\": \"openid-connect\",
    \"enabled\": true,
    \"publicClient\": false,
    \"secret\": \"${SECRET}\",
    \"standardFlowEnabled\": true,
    \"directAccessGrantsEnabled\": false,
    \"serviceAccountsEnabled\": true,
    \"rootUrl\": \"${PORTAL_URL}\",
    \"redirectUris\": [\"${PORTAL_URL}/login/oauth2/code/*\"],
    \"webOrigins\": [\"${PORTAL_URL}\"],
    \"attributes\": {\"post.logout.redirect.uris\": \"${PORTAL_URL}/*\"}
  }" >/dev/null
  PORTAL_UUID=$(client_uuid "$PORTAL_CLIENT_ID")
  log "OIDC client '${PORTAL_CLIENT_ID}' created."
else
  warn "OIDC client '${PORTAL_CLIENT_ID}' exists."
fi
SECRET=$(kc GET "$A/clients/${PORTAL_UUID}/client-secret" | json "d['value']")

# realm roles → "roles" claim in ID token / userinfo (portal reads portal-admin from it)
ensure_mapper "$PORTAL_UUID" "realm-roles" '{
  "name": "realm-roles",
  "protocol": "openid-connect",
  "protocolMapper": "oidc-usermodel-realm-role-mapper",
  "config": {
    "claim.name": "roles",
    "jsonType.label": "String",
    "multivalued": "true",
    "id.token.claim": "true",
    "access.token.claim": "true",
    "userinfo.token.claim": "true"
  }
}'

# Service account: may read and update users (to edit awsRoles), nothing more
SA_ID=$(kc GET "$A/clients/${PORTAL_UUID}/service-account-user" | json "d['id']")
RM_UUID=$(client_uuid "realm-management")
SA_ROLES=$(kc GET "$A/clients/${RM_UUID}/roles" | python3 -c "
import sys,json
want={'view-users','manage-users','query-users'}
print(json.dumps([{'id':r['id'],'name':r['name']} for r in json.load(sys.stdin) if r['name'] in want]))")
kc POST "$A/users/${SA_ID}/role-mappings/clients/${RM_UUID}" "$SA_ROLES" >/dev/null
log "Service account granted realm-management: view-users, manage-users, query-users."

# ---------------------------------------------------------------------------
# 4. SAML client for AWS (same settings that work in the demo realm)
# ---------------------------------------------------------------------------
AWS_UUID=$(client_uuid "$AWS_CLIENT_ID")
if [[ -z "$AWS_UUID" ]]; then
  kc POST "$A/clients" '{
    "clientId": "urn:amazon:webservices",
    "name": "Amazon Web Services",
    "protocol": "saml",
    "enabled": true,
    "publicClient": false,
    "frontchannelLogout": true,
    "attributes": {
      "saml.authnstatement": "true",
      "saml.server.signature": "true",
      "saml.assertion.signature": "true",
      "saml.signature.algorithm": "RSA_SHA256",
      "saml_assertion_consumer_url_post": "https://signin.aws.amazon.com/saml",
      "saml_idp_initiated_sso_url_name": "amazon-aws",
      "saml.assertion.lifespan": "180",
      "saml.encrypt": "false",
      "saml.client.signature": "false",
      "saml.force.post.binding": "true",
      "saml.onetimeuse.condition": "false"
    },
    "redirectUris": ["https://signin.aws.amazon.com/saml"],
    "baseUrl": "https://signin.aws.amazon.com/saml"
  }' >/dev/null
  AWS_UUID=$(client_uuid "$AWS_CLIENT_ID")
  log "SAML client '${AWS_CLIENT_ID}' created."
else
  warn "SAML client '${AWS_CLIENT_ID}' exists."
fi

# role_list would add Name="Role" (basic format) with realm roles — AWS rejects it
ROLE_LIST_ID=$(kc GET "$A/clients/${AWS_UUID}/default-client-scopes" | json "next((s['id'] for s in d if s['name']=='role_list'), None)")
if [[ -n "$ROLE_LIST_ID" ]]; then
  kc DELETE "$A/clients/${AWS_UUID}/default-client-scopes/${ROLE_LIST_ID}" >/dev/null
  log "role_list scope removed from SAML client."
fi

ensure_mapper "$AWS_UUID" "RoleSessionName" '{
  "name": "RoleSessionName",
  "protocol": "saml",
  "protocolMapper": "saml-user-property-mapper",
  "config": {
    "attribute.nameformat": "URI Reference",
    "attribute.name": "https://aws.amazon.com/SAML/Attributes/RoleSessionName",
    "user.attribute": "username",
    "friendly.name": "RoleSessionName"
  }
}'
ensure_mapper "$AWS_UUID" "AWSRole" '{
  "name": "AWSRole",
  "protocol": "saml",
  "protocolMapper": "saml-user-attribute-mapper",
  "config": {
    "attribute.nameformat": "URI Reference",
    "attribute.name": "https://aws.amazon.com/SAML/Attributes/Role",
    "user.attribute": "awsRoles",
    "friendly.name": "Role",
    "aggregate.attrs": "true",
    "multivalued": "true"
  }
}'

# ---------------------------------------------------------------------------
# 5. Bootstrap admin user
# ---------------------------------------------------------------------------
ADMIN_ID=$(kc GET "$A/users?username=${PORTAL_ADMIN_USER}&exact=true" | json "d[0]['id'] if d else None")
if [[ -z "$ADMIN_ID" ]]; then
  BODY=$(python3 -c "
import json,sys
print(json.dumps({'username':sys.argv[1],'email':sys.argv[2],'firstName':'Portal','lastName':'Admin',
  'enabled':True,'emailVerified':True,
  'credentials':[{'type':'password','value':sys.argv[3],'temporary':sys.argv[4]=='true'}]}))" \
  "$PORTAL_ADMIN_USER" "$PORTAL_ADMIN_EMAIL" "$PORTAL_ADMIN_PASSWORD" "$PORTAL_ADMIN_TEMP_PASSWORD")
  kc POST "$A/users" "$BODY" >/dev/null
  ADMIN_ID=$(kc GET "$A/users?username=${PORTAL_ADMIN_USER}&exact=true" | json "d[0]['id']")
  if [[ "$PORTAL_ADMIN_TEMP_PASSWORD" == "true" ]]; then
    log "Admin user '${PORTAL_ADMIN_USER}' created (temporary password — must be changed at first sign-in)."
  else
    log "Admin user '${PORTAL_ADMIN_USER}' created."
  fi
else
  warn "Admin user '${PORTAL_ADMIN_USER}' exists."
fi
ROLE_JSON=$(kc GET "$A/roles/${ADMIN_ROLE}" | python3 -c "import sys,json; r=json.load(sys.stdin); print(json.dumps([{'id':r['id'],'name':r['name']}]))")
kc POST "$A/users/${ADMIN_ID}/role-mappings/realm" "$ROLE_JSON" >/dev/null
log "'${PORTAL_ADMIN_USER}' has ${ADMIN_ROLE}."

# ---------------------------------------------------------------------------
# 6. Outputs
# ---------------------------------------------------------------------------
mkdir -p "${PORTAL_DIR}/aws"
curl -sf "${KC_URL}/realms/${REALM}/protocol/saml/descriptor" -o "${PORTAL_DIR}/aws/keycloak-portal-idp-metadata.xml"
log "IdP metadata → access-portal/aws/keycloak-portal-idp-metadata.xml"

umask 077
cat > "${PORTAL_DIR}/.env" <<EOF
KEYCLOAK_URL=${KC_URL}
KEYCLOAK_REALM=${REALM}
PORTAL_CLIENT_ID=${PORTAL_CLIENT_ID}
PORTAL_CLIENT_SECRET=${SECRET}
EOF
log "Client secret → access-portal/.env"

echo ""
echo "=================================================================="
echo -e "${GREEN}Portal realm ready${NC}"
echo "=================================================================="
echo "  Realm        : ${REALM}"
echo "  Admin login  : ${PORTAL_ADMIN_USER} / (PORTAL_ADMIN_PASSWORD)$([[ "$PORTAL_ADMIN_TEMP_PASSWORD" == "true" ]] && echo " — one-time, Keycloak asks for a new one")"
echo "  More admins  : ./scripts/grant-portal-admin.sh <username>"
echo "  Register     : users self-register on the portal's login page"
echo "  AWS SSO URL  : ${KC_URL}/realms/${REALM}/protocol/saml/clients/amazon-aws"
echo ""
echo "  Next: ./scripts/setup-aws-provider.sh"
echo "=================================================================="
