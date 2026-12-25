#!/usr/bin/env bash
# =============================================================================
# teardown.sh — removes everything the access portal created, so setup can be
# re-run from scratch. Does NOT touch the root demo (realm aws-saml, IAM
# provider KeycloakIDP, roles KeycloakReadOnly/KeycloakAdmin, root containers).
#
# Removes:
#   Keycloak realm aws-portal (all its users, clients, sessions)
#   Portal Postgres container + volume
#   IAM SAML provider KeycloakPortalIDP
#   Every IAM role that trusts KeycloakPortalIDP (policies detached first)
#   Generated files: .env, aws/keycloak-portal-idp-metadata.xml, aws/trust-policy.json
#
# Stop the portal app (./run-portal.sh) yourself before running this.
#   ./scripts/teardown.sh          # asks for confirmation
#   ./scripts/teardown.sh --yes
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORTAL_DIR="$(dirname "$SCRIPT_DIR")"
KC_URL="${KC_URL:-http://localhost:8080}"
KC_ADMIN="${KC_ADMIN:-admin}"
KC_PASS="${KC_PASS:-admin_password}"
REALM="${REALM:-aws-portal}"
IDP_NAME="${AWS_SAML_PROVIDER_NAME:-KeycloakPortalIDP}"

[[ "$REALM" != "aws-saml" && "$IDP_NAME" != "KeycloakIDP" ]] || { echo "Refusing to remove the demo's realm/provider." >&2; exit 1; }

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
IDP_ARN="arn:aws:iam::${ACCOUNT}:saml-provider/${IDP_NAME}"

# IAM roles whose trust policy names the portal provider
ROLES=$(aws iam list-roles --output json | python3 -c "
import sys,json
arn=sys.argv[1]
for r in json.load(sys.stdin)['Roles']:
    if arn in json.dumps(r['AssumeRolePolicyDocument']):
        print(r['RoleName'])" "$IDP_ARN")

echo "This will remove:"
echo "  Keycloak realm : ${REALM}"
echo "  Portal DB      : access-portal-db container + volume"
echo "  IAM provider   : ${IDP_ARN}"
echo "  IAM roles      : ${ROLES:-(none)}" | tr '\n' ' '; echo
if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "Continue? [y/N] " ans
  [[ "$ans" == "y" || "$ans" == "Y" ]] || { echo "Aborted."; exit 1; }
fi

# Keycloak realm
TOKEN=$(curl -sf -X POST "${KC_URL}/realms/master/protocol/openid-connect/token" \
  -d "username=${KC_ADMIN}" --data-urlencode "password=${KC_PASS}" \
  -d "grant_type=password&client_id=admin-cli" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['access_token'])") || TOKEN=""
if [[ -n "$TOKEN" ]]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "${KC_URL}/admin/realms/${REALM}" -H "Authorization: Bearer ${TOKEN}")
  case "$code" in
    204) echo "[✓] Realm ${REALM} deleted." ;;
    404) echo "[i] Realm ${REALM} not found." ;;
    *)   echo "[!] Deleting realm returned HTTP ${code}." ;;
  esac
else
  echo "[!] Keycloak not reachable — realm not deleted."
fi

# Portal database
docker compose -f "${PORTAL_DIR}/docker-compose.yml" down -v 2>&1 | tail -1
echo "[✓] Portal database removed."

# IAM roles, then provider
for role in $ROLES; do
  for p in $(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text); do
    aws iam detach-role-policy --role-name "$role" --policy-arn "$p"
  done
  for p in $(aws iam list-role-policies --role-name "$role" --query 'PolicyNames[]' --output text); do
    aws iam delete-role-policy --role-name "$role" --policy-name "$p"
  done
  aws iam delete-role --role-name "$role"
  echo "[✓] IAM role ${role} deleted."
done
if aws iam get-saml-provider --saml-provider-arn "$IDP_ARN" >/dev/null 2>&1; then
  aws iam delete-saml-provider --saml-provider-arn "$IDP_ARN"
  echo "[✓] IAM SAML provider ${IDP_NAME} deleted."
else
  echo "[i] IAM SAML provider ${IDP_NAME} not found."
fi

rm -f "${PORTAL_DIR}/.env" "${PORTAL_DIR}/aws/keycloak-portal-idp-metadata.xml" "${PORTAL_DIR}/aws/trust-policy.json"
echo "[✓] Generated files removed."
echo "Done. Re-run the setup steps in access-portal/README.md to start fresh."
