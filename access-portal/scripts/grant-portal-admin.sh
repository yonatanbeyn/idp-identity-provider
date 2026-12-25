#!/usr/bin/env bash
# =============================================================================
# grant-portal-admin.sh <username> [--revoke]
# Makes an existing (e.g. self-registered) user a portal admin, or removes it.
# Needs Keycloak master-admin credentials (KC_ADMIN / KC_PASS).
# The user must sign out of the portal and back in for the change to show.
#
#   ./scripts/grant-portal-admin.sh dana
#   ./scripts/grant-portal-admin.sh dana --revoke
# =============================================================================
set -euo pipefail

KC_URL="${KC_URL:-http://localhost:8080}"
KC_ADMIN="${KC_ADMIN:-admin}"
KC_PASS="${KC_PASS:-admin_password}"
REALM="${REALM:-aws-portal}"
ADMIN_ROLE="portal-admin"

[[ $# -ge 1 ]] || { sed -n '3,10p' "$0"; exit 1; }
USERNAME="$1"
ACTION="${2:-}"

json() { python3 -c "import sys,json; d=json.load(sys.stdin); r=($1); print('' if r is None else r)"; }

TOKEN=$(curl -sf -X POST "${KC_URL}/realms/master/protocol/openid-connect/token" \
  -d "username=${KC_ADMIN}" --data-urlencode "password=${KC_PASS}" \
  -d "grant_type=password&client_id=admin-cli" | json "d['access_token']") \
  || { echo "Could not get a Keycloak admin token from ${KC_URL}." >&2; exit 1; }
AUTH="Authorization: Bearer ${TOKEN}"
A="${KC_URL}/admin/realms/${REALM}"

USER_ID=$(curl -sf -G "${A}/users" --data-urlencode "username=${USERNAME}" -d exact=true -H "$AUTH" \
  | json "d[0]['id'] if d else None")
[[ -n "$USER_ID" ]] || { echo "No user '${USERNAME}' in realm '${REALM}'." >&2; exit 1; }

ROLE_JSON=$(curl -sf "${A}/roles/${ADMIN_ROLE}" -H "$AUTH" \
  | python3 -c "import sys,json; r=json.load(sys.stdin); print(json.dumps([{'id':r['id'],'name':r['name']}]))")

if [[ "$ACTION" == "--revoke" ]]; then
  curl -sf -X DELETE "${A}/users/${USER_ID}/role-mappings/realm" -H "$AUTH" \
    -H "Content-Type: application/json" -d "$ROLE_JSON"
  echo "[✓] Removed ${ADMIN_ROLE} from '${USERNAME}'."
else
  curl -sf -X POST "${A}/users/${USER_ID}/role-mappings/realm" -H "$AUTH" \
    -H "Content-Type: application/json" -d "$ROLE_JSON"
  echo "[✓] '${USERNAME}' is now a ${ADMIN_ROLE}."
fi
echo "    The user must sign out of the portal and sign in again to see the change."
