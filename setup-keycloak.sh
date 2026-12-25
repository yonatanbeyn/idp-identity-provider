#!/usr/bin/env bash
# =============================================================================
# setup-keycloak.sh
# Configures Keycloak as a SAML IdP for AWS SSO / IAM federation.
#
# What this script creates:
#   Realm   : aws-saml
#   Client  : urn:amazon:webservices  (SAML 2.0 SP)
#   Roles   :
#       - ADFS_ReadOnly  (maps to AWS IAM role ReadOnlyAccess)
#       - ADFS_Admin     (maps to AWS IAM role AdministratorAccess)
#   Users   :
#       - alice  → 1 role  (ADFS_ReadOnly)
#       - bob    → 2 roles (ADFS_ReadOnly + ADFS_Admin)
#
# Prerequisite: Keycloak running at http://localhost:8080
# =============================================================================
set -euo pipefail

KC_URL="http://localhost:8080"
KC_ADMIN="admin"
KC_PASS="admin_password"
REALM="aws-saml"

# ---------------------------------------------------------------------------
# Colours
# ---------------------------------------------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $*"; }
info() { echo -e "${BLUE}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[✗]${NC} $*"; exit 1; }

# ---------------------------------------------------------------------------
# 0. Wait for Keycloak
# ---------------------------------------------------------------------------
info "Waiting for Keycloak to be ready..."
for i in $(seq 1 30); do
  if curl -sf "${KC_URL}/health/ready" > /dev/null 2>&1; then
    log "Keycloak is up."
    break
  fi
  echo "  attempt $i/30 — sleeping 5s..."
  sleep 5
  [[ $i -eq 30 ]] && die "Keycloak did not start in time."
done

# ---------------------------------------------------------------------------
# 1. Get admin token
# ---------------------------------------------------------------------------
info "Obtaining admin access token..."
TOKEN=$(curl -sf -X POST "${KC_URL}/realms/master/protocol/openid-connect/token" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "username=${KC_ADMIN}&password=${KC_PASS}&grant_type=password&client_id=admin-cli" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])")
[[ -z "$TOKEN" ]] && die "Failed to get admin token."
log "Admin token acquired."

auth_header() { echo "Authorization: Bearer ${TOKEN}"; }

kc_post() {
  local path="$1"; shift
  curl -sf -X POST "${KC_URL}${path}" \
    -H "$(auth_header)" \
    -H "Content-Type: application/json" \
    "$@"
}
kc_get() {
  local path="$1"; shift
  curl -sf "${KC_URL}${path}" \
    -H "$(auth_header)" \
    "$@"
}
kc_put() {
  local path="$1"; shift
  curl -sf -X PUT "${KC_URL}${path}" \
    -H "$(auth_header)" \
    -H "Content-Type: application/json" \
    "$@"
}

# ---------------------------------------------------------------------------
# 2. Create realm
# ---------------------------------------------------------------------------
info "Creating realm: ${REALM}..."
REALM_EXISTS=$(kc_get "/admin/realms" | python3 -c "
import sys,json
realms=[r['realm'] for r in json.load(sys.stdin)]
print('yes' if '${REALM}' in realms else 'no')
")
if [[ "$REALM_EXISTS" == "yes" ]]; then
  warn "Realm '${REALM}' already exists — skipping creation."
else
  kc_post "/admin/realms" -d @- <<EOF
{
  "realm": "${REALM}",
  "displayName": "AWS SAML Federation",
  "enabled": true,
  "sslRequired": "none",
  "registrationAllowed": false,
  "loginWithEmailAllowed": true,
  "duplicateEmailsAllowed": false
}
EOF
  log "Realm '${REALM}' created."
fi

# Allow admins to set arbitrary user attributes (needed for awsRoles)
info "Enabling unmanaged user attributes..."
PROFILE_JSON=$(kc_get "/admin/realms/${REALM}/users/profile")
PROFILE_UPDATED=$(echo "$PROFILE_JSON" | python3 -c "
import sys,json
d=json.load(sys.stdin)
d['unmanagedAttributePolicy']='ADMIN_EDIT'
print(json.dumps(d))
")
curl -sf -X PUT "${KC_URL}/admin/realms/${REALM}/users/profile" \
  -H "$(auth_header)" \
  -H "Content-Type: application/json" \
  -d "$PROFILE_UPDATED"
log "Unmanaged attributes enabled."

# Disable VERIFY_PROFILE required action so it doesn't intercept SAML logins
info "Disabling VERIFY_PROFILE required action..."
curl -sf -X PUT "${KC_URL}/admin/realms/${REALM}/authentication/required-actions/VERIFY_PROFILE" \
  -H "$(auth_header)" \
  -H "Content-Type: application/json" \
  -d '{"alias":"VERIFY_PROFILE","name":"Verify Profile","providerId":"VERIFY_PROFILE","enabled":false,"defaultAction":false,"priority":90,"config":{}}' \
  || warn "VERIFY_PROFILE action not found — skipping."
log "VERIFY_PROFILE disabled."

# ---------------------------------------------------------------------------
# 3. Create SAML client (SP = AWS)
# ---------------------------------------------------------------------------
# AWS SAML endpoint for sign-in
AWS_SAML_URL="https://signin.aws.amazon.com/saml"
CLIENT_ID="urn:amazon:webservices"

info "Creating SAML client: ${CLIENT_ID}..."
CLIENT_EXISTS=$(kc_get "/admin/realms/${REALM}/clients" \
  | python3 -c "
import sys,json
clients=[c['clientId'] for c in json.load(sys.stdin)]
print('yes' if '${CLIENT_ID}' in clients else 'no')
")
if [[ "$CLIENT_EXISTS" == "yes" ]]; then
  warn "Client '${CLIENT_ID}' already exists — skipping creation."
else
  kc_post "/admin/realms/${REALM}/clients" -d @- <<'ENDJSON'
{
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
    "saml.force.post.binding": "true",
    "saml.multivalued.roles": "false",
    "saml.onetimeuse.condition": "false"
  },
  "redirectUris": ["https://signin.aws.amazon.com/saml"],
  "adminUrl": "https://signin.aws.amazon.com/saml",
  "baseUrl": "https://signin.aws.amazon.com/saml"
}
ENDJSON
  log "SAML client created."
fi

# Get internal client UUID
CLIENT_UUID=$(kc_get "/admin/realms/${REALM}/clients?clientId=${CLIENT_ID}" \
  | python3 -c "import sys,json; data=json.load(sys.stdin); print(data[0]['id'])")
info "Client UUID: ${CLIENT_UUID}"

# Remove the built-in 'role_list' default client scope — it emits a bare
# Name="Role" attribute (NameFormat=basic) that contains realm roles, which
# confuses AWS STS. We use a custom user-attribute mapper instead.
info "Removing role_list default client scope..."
ROLE_LIST_SCOPE_ID=$(curl -sf \
  "${KC_URL}/admin/realms/${REALM}/clients/${CLIENT_UUID}/default-client-scopes" \
  -H "$(auth_header)" \
  | python3 -c "
import sys,json
scopes=json.load(sys.stdin)
hit=[s['id'] for s in scopes if s['name']=='role_list']
print(hit[0] if hit else '')
")
if [[ -n "$ROLE_LIST_SCOPE_ID" ]]; then
  curl -sf -X DELETE \
    "${KC_URL}/admin/realms/${REALM}/clients/${CLIENT_UUID}/default-client-scopes/${ROLE_LIST_SCOPE_ID}" \
    -H "$(auth_header)"
  log "role_list scope removed."
else
  warn "role_list scope not found on client — skipping."
fi

# ---------------------------------------------------------------------------
# 4. Add protocol mappers (SAML attribute mappings AWS requires)
# ---------------------------------------------------------------------------
info "Adding SAML protocol mappers..."

# RoleSessionName — maps username property → AWS session name attribute
curl -sf -X POST "${KC_URL}/admin/realms/${REALM}/clients/${CLIENT_UUID}/protocol-mappers/models" \
  -H "$(auth_header)" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "RoleSessionName",
    "protocol": "saml",
    "protocolMapper": "saml-user-property-mapper",
    "consentRequired": false,
    "config": {
      "attribute.nameformat": "URI Reference",
      "attribute.name": "https://aws.amazon.com/SAML/Attributes/RoleSessionName",
      "user.attribute": "username",
      "friendly.name": "RoleSessionName"
    }
  }' || warn "RoleSessionName mapper may already exist."

# AWSRole — reads the multivalued awsRoles user attribute and emits the
# https://aws.amazon.com/SAML/Attributes/Role attribute with one value per role.
# The awsRoles attribute is set to "<role-arn>,<idp-arn>" strings by setup-aws.sh.
curl -sf -X POST "${KC_URL}/admin/realms/${REALM}/clients/${CLIENT_UUID}/protocol-mappers/models" \
  -H "$(auth_header)" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "AWSRole",
    "protocol": "saml",
    "protocolMapper": "saml-user-attribute-mapper",
    "consentRequired": false,
    "config": {
      "attribute.nameformat": "URI Reference",
      "attribute.name": "https://aws.amazon.com/SAML/Attributes/Role",
      "user.attribute": "awsRoles",
      "friendly.name": "Role",
      "aggregate.attrs": "true",
      "multivalued": "true"
    }
  }' || warn "AWSRole mapper may already exist."

log "Protocol mappers added."

# ---------------------------------------------------------------------------
# 5. Create client roles  (format: <arn:role>,<arn:saml-provider>)
#    These will be replaced with real ARNs after AWS setup.
#    Placeholders work for local testing; run update-roles.sh after AWS step.
# ---------------------------------------------------------------------------
info "Creating client roles..."

AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-123456789012}"
IDP_NAME="${IDP_NAME:-KeycloakIDP}"

ROLE_READONLY="arn:aws:iam::${AWS_ACCOUNT_ID}:role/KeycloakReadOnly,arn:aws:iam::${AWS_ACCOUNT_ID}:saml-provider/${IDP_NAME}"
ROLE_ADMIN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/KeycloakAdmin,arn:aws:iam::${AWS_ACCOUNT_ID}:saml-provider/${IDP_NAME}"

create_client_role() {
  local role_name="$1" role_description="$2"
  curl -sf -X POST "${KC_URL}/admin/realms/${REALM}/clients/${CLIENT_UUID}/roles" \
    -H "$(auth_header)" \
    -H "Content-Type: application/json" \
    -d "{\"name\": \"${role_name}\", \"description\": \"${role_description}\"}" \
    || warn "Role '${role_name}' may already exist."
}

create_client_role "ADFS_ReadOnly"  "${ROLE_READONLY}"
create_client_role "ADFS_Admin"     "${ROLE_ADMIN}"
log "Client roles created."

# Get role objects
get_role_id() {
  kc_get "/admin/realms/${REALM}/clients/${CLIENT_UUID}/roles/$1" \
    | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])"
}
ROLE_RO_ID=$(get_role_id "ADFS_ReadOnly")
ROLE_AD_ID=$(get_role_id "ADFS_Admin")

# ---------------------------------------------------------------------------
# 6. Create users
# ---------------------------------------------------------------------------
info "Creating users..."

create_user() {
  local username="$1" email="$2" first="$3" last="$4" pass="$5"
  # Check if exists
  local exists
  exists=$(kc_get "/admin/realms/${REALM}/users?username=${username}" \
    | python3 -c "import sys,json; d=json.load(sys.stdin); print('yes' if d else 'no')")
  if [[ "$exists" == "yes" ]]; then
    warn "User '${username}' already exists."
    kc_get "/admin/realms/${REALM}/users?username=${username}" \
      | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])"
    return
  fi
  curl -sf -X POST "${KC_URL}/admin/realms/${REALM}/users" \
    -H "$(auth_header)" \
    -H "Content-Type: application/json" \
    -d @- <<EOF
{
  "username": "${username}",
  "email": "${email}",
  "firstName": "${first}",
  "lastName": "${last}",
  "enabled": true,
  "emailVerified": true,
  "credentials": [{"type": "password", "value": "${pass}", "temporary": false}]
}
EOF
  kc_get "/admin/realms/${REALM}/users?username=${username}" \
    | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])"
}

ALICE_ID=$(create_user "alice" "alice@example.com" "Alice" "Smith"  "Alice@1234!")
BOB_ID=$(create_user   "bob"   "bob@example.com"   "Bob"   "Jones"  "Bob@1234!")
log "Users created — alice: ${ALICE_ID}, bob: ${BOB_ID}"

# ---------------------------------------------------------------------------
# 7. Assign roles
#    alice → ADFS_ReadOnly  (single role)
#    bob   → ADFS_ReadOnly + ADFS_Admin  (multiple roles)
# ---------------------------------------------------------------------------
info "Assigning roles to users..."

assign_role() {
  local user_id="$1" role_id="$2" role_name="$3"
  curl -sf -X POST \
    "${KC_URL}/admin/realms/${REALM}/users/${user_id}/role-mappings/clients/${CLIENT_UUID}" \
    -H "$(auth_header)" \
    -H "Content-Type: application/json" \
    -d "[{\"id\": \"${role_id}\", \"name\": \"${role_name}\"}]" \
    || warn "Role assignment may already exist."
}

# alice → ReadOnly only
assign_role "$ALICE_ID" "$ROLE_RO_ID" "ADFS_ReadOnly"
log "alice assigned: ADFS_ReadOnly"

# bob → ReadOnly + Admin
assign_role "$BOB_ID" "$ROLE_RO_ID" "ADFS_ReadOnly"
assign_role "$BOB_ID" "$ROLE_AD_ID" "ADFS_Admin"
log "bob assigned: ADFS_ReadOnly + ADFS_Admin"

# ---------------------------------------------------------------------------
# 8. Export IdP metadata URL
# ---------------------------------------------------------------------------
METADATA_URL="${KC_URL}/realms/${REALM}/protocol/saml/descriptor"
info "Downloading IdP metadata..."
curl -sf "${METADATA_URL}" -o keycloak-idp-metadata.xml
log "IdP metadata saved to keycloak-idp-metadata.xml"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo -e "${GREEN}Keycloak SAML IdP Setup Complete${NC}"
echo "=================================================================="
echo ""
echo "  Realm          : ${REALM}"
echo "  Admin console  : ${KC_URL}/admin/master/console/#/${REALM}"
echo "  SAML Metadata  : ${METADATA_URL}"
echo "  Metadata file  : ./keycloak-idp-metadata.xml"
echo ""
echo "  Users:"
echo "    alice / Alice@1234!  → 1 role  (ADFS_ReadOnly)"
echo "    bob   / Bob@1234!    → 2 roles (ADFS_ReadOnly + ADFS_Admin)"
echo ""
echo "  Next step: run ./setup-aws.sh"
echo "=================================================================="