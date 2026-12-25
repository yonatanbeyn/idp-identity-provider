#!/usr/bin/env bash
# =============================================================================
# admin-create-role.sh <RoleName> <policy-arn> [policy-arn...] [--description "..."]
# Convenience for the admin: creates an IAM role that trusts the portal's SAML
# provider and attaches managed policies. Creating the role in the AWS console
# with access-portal/aws/trust-policy.json works just as well.
#
#   ./scripts/admin-create-role.sh PortalReadOnly arn:aws:iam::aws:policy/ReadOnlyAccess \
#       --description "Read-only access to all services"
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRUST_FILE="$(dirname "$SCRIPT_DIR")/aws/trust-policy.json"

[[ $# -ge 2 ]] || { sed -n '3,10p' "$0"; exit 1; }
[[ -f "$TRUST_FILE" ]] || { echo "Missing ${TRUST_FILE}. Run ./scripts/setup-aws-provider.sh first." >&2; exit 1; }

ROLE="$1"; shift
DESCRIPTION="Requestable via the AWS Access Portal"
POLICIES=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --description) DESCRIPTION="$2"; shift 2 ;;
    *) POLICIES+=("$1"); shift ;;
  esac
done
[[ ${#POLICIES[@]} -gt 0 ]] || { echo "Give at least one policy ARN." >&2; exit 1; }

if aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROLE" --policy-document "file://${TRUST_FILE}"
  echo "[!] Role ${ROLE} existed — trust policy updated."
else
  aws iam create-role --role-name "$ROLE" \
    --assume-role-policy-document "file://${TRUST_FILE}" \
    --description "$DESCRIPTION" \
    --max-session-duration 3600 >/dev/null
  echo "[✓] Role ${ROLE} created."
fi
for p in "${POLICIES[@]}"; do
  aws iam attach-role-policy --role-name "$ROLE" --policy-arn "$p"
  echo "[✓] Attached ${p}"
done
echo "It appears in the portal dropdown within a minute (or press 'Refresh from AWS' on the admin page)."
