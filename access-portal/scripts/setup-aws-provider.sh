#!/usr/bin/env bash
# =============================================================================
# setup-aws-provider.sh
# One-time (and after any realm signing-key change): registers the aws-portal
# realm as an IAM SAML provider. Creates NO roles — the admin creates roles
# with the trust policy written to access-portal/aws/trust-policy.json
# (or with ./scripts/admin-create-role.sh).
#
# The demo's provider "KeycloakIDP" is not touched.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORTAL_DIR="$(dirname "$SCRIPT_DIR")"
METADATA_FILE="${PORTAL_DIR}/aws/keycloak-portal-idp-metadata.xml"
TRUST_FILE="${PORTAL_DIR}/aws/trust-policy.json"
IDP_NAME="${AWS_SAML_PROVIDER_NAME:-KeycloakPortalIDP}"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; RED='\033[0;31m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $*"; }
info() { echo -e "${BLUE}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }

command -v aws >/dev/null || die "AWS CLI not found."
[[ -f "$METADATA_FILE" ]] || die "Missing ${METADATA_FILE}. Run ./scripts/setup-portal-realm.sh first."

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
IDP_ARN="arn:aws:iam::${ACCOUNT}:saml-provider/${IDP_NAME}"
info "AWS account: ${ACCOUNT}"

if aws iam get-saml-provider --saml-provider-arn "$IDP_ARN" >/dev/null 2>&1; then
  aws iam update-saml-provider --saml-provider-arn "$IDP_ARN" \
    --saml-metadata-document "file://${METADATA_FILE}" >/dev/null
  log "SAML provider '${IDP_NAME}' metadata updated."
else
  aws iam create-saml-provider --name "$IDP_NAME" \
    --saml-metadata-document "file://${METADATA_FILE}" >/dev/null
  log "SAML provider '${IDP_NAME}' created."
fi

cat > "$TRUST_FILE" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Federated": "${IDP_ARN}" },
      "Action": "sts:AssumeRoleWithSAML",
      "Condition": {
        "StringEquals": { "SAML:aud": "https://signin.aws.amazon.com/saml" }
      }
    }
  ]
}
EOF
log "Trust policy template → access-portal/aws/trust-policy.json"

echo ""
echo "=================================================================="
echo -e "${GREEN}AWS SAML provider ready${NC}: ${IDP_ARN}"
echo "=================================================================="
echo "  Any IAM role with this trust policy shows up in the portal dropdown."
echo "  Create one, for example:"
echo "    ./scripts/admin-create-role.sh PortalReadOnly arn:aws:iam::aws:policy/ReadOnlyAccess"
echo ""
echo "  The portal itself needs AWS credentials allowed to: iam:ListRoles, sts:GetCallerIdentity"
echo "=================================================================="
