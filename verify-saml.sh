#!/usr/bin/env bash
# =============================================================================
# verify-saml.sh
# Verifies the Keycloak → AWS SAML federation by:
#   1. Obtaining a SAML assertion from Keycloak for a given user
#   2. Decoding and displaying the assertion contents (roles, attributes)
#   3. Exchanging the assertion with AWS STS (sts:AssumeRoleWithSAML)
#   4. Printing the temporary AWS credentials
#
# Usage:
#   ./verify-saml.sh alice ADFS_ReadOnly
#   ./verify-saml.sh bob   ADFS_ReadOnly
#   ./verify-saml.sh bob   ADFS_Admin
# =============================================================================
set -euo pipefail

USERNAME="${1:-alice}"
ROLE_NAME="${2:-ADFS_ReadOnly}"

KC_URL="http://localhost:8080"
REALM="aws-saml"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
log()     { echo -e "${GREEN}[✓]${NC} $*"; }
info()    { echo -e "${BLUE}[i]${NC} $*"; }
section() { echo -e "\n${CYAN}══════════════════════════════════════════════════${NC}"; echo -e "${CYAN}  $*${NC}"; echo -e "${CYAN}══════════════════════════════════════════════════${NC}"; }
die()     { echo -e "${RED}[✗]${NC} $*"; exit 1; }

# Password lookup
case "$USERNAME" in
  alice) PASSWORD="Alice@1234!" ;;
  bob)   PASSWORD="Bob@1234!" ;;
  *)     die "Unknown user '${USERNAME}'. Use 'alice' or 'bob'." ;;
esac

command -v python3 &>/dev/null || die "python3 required"
command -v aws     &>/dev/null || die "aws CLI required"

# ---------------------------------------------------------------------------
# Step 1: Get AWS account ID and resolve ARNs
# ---------------------------------------------------------------------------
section "Step 1 — Resolve AWS ARNs"
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
IDP_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:saml-provider/KeycloakIDP"

case "$ROLE_NAME" in
  ADFS_ReadOnly) ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/KeycloakReadOnly" ;;
  ADFS_Admin)    ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/KeycloakAdmin" ;;
  *)             die "Unknown role '${ROLE_NAME}'. Use ADFS_ReadOnly or ADFS_Admin." ;;
esac

info "User         : ${USERNAME}"
info "Role name    : ${ROLE_NAME}"
info "Role ARN     : ${ROLE_ARN}"
info "IdP ARN      : ${IDP_ARN}"

# ---------------------------------------------------------------------------
# Step 2: Authenticate to Keycloak and get SAML response
# ---------------------------------------------------------------------------
section "Step 2 — Obtain SAML Assertion from Keycloak"

# IdP-initiated SSO uses the saml_idp_initiated_sso_url_name ("amazon-aws"),
# NOT the raw client ID. Python urllib handles cookies + redirects reliably.
IDP_SSO_URL="${KC_URL}/realms/${REALM}/protocol/saml/clients/amazon-aws"
info "Authenticating '${USERNAME}' via Keycloak IdP-initiated SSO..."
info "IdP SSO URL: ${IDP_SSO_URL}"

SAML_RESPONSE=$(python3 - "${KC_URL}" "${REALM}" "${USERNAME}" "${PASSWORD}" <<'PYEOF'
import sys, re, urllib.request, urllib.parse, http.cookiejar

kc_url, realm, username, password = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

jar    = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))

# 1. GET IdP-initiated SSO → Keycloak redirects to its login page
sso_url = f"{kc_url}/realms/{realm}/protocol/saml/clients/amazon-aws"
resp    = opener.open(sso_url)
html    = resp.read().decode("utf-8")

# 2. Extract login form action (un-escape HTML entities)
m = re.search(r'action="([^"]+)"', html)
if not m:
    print(f"ERROR: no login form found\n{html[:800]}", file=sys.stderr)
    sys.exit(1)
form_action = m.group(1).replace("&amp;", "&")

# 3. POST credentials; Keycloak generates SAML assertion and returns
#    an HTML auto-submit form pointing to https://signin.aws.amazon.com/saml
data = urllib.parse.urlencode({"username": username, "password": password}).encode()
req  = urllib.request.Request(form_action, data=data)
req.add_header("Content-Type", "application/x-www-form-urlencoded")
resp = opener.open(req)
html = resp.read().decode("utf-8")

# 4. Extract SAMLResponse (handle both attribute orderings)
m = re.search(r'name="SAMLResponse"\s+value="([^"]+)"', html) or \
    re.search(r'value="([^"]+)"\s+name="SAMLResponse"',  html)
if not m:
    print(f"ERROR: SAMLResponse not in response\n{html[:1500]}", file=sys.stderr)
    sys.exit(2)
# Strip any whitespace (newlines, spaces) that may have entered the base64 value
print(m.group(1).replace('\n','').replace('\r','').replace(' ',''))
PYEOF
) || true

if [[ -z "${SAML_RESPONSE:-}" ]]; then
  echo ""
  echo -e "${YELLOW}[!] Automatic extraction failed. Use the manual method:${NC}"
  echo ""
  echo "  1. Open in browser: ${IDP_SSO_URL}"
  echo "  2. Log in as ${USERNAME} / ${PASSWORD}"
  echo "  3. DevTools → Network → POST to signin.aws.amazon.com/saml → copy SAMLResponse"
  echo "  4. Re-run:"
  echo "       SAML_RESPONSE='<paste>' ./verify-saml.sh ${USERNAME} ${ROLE_NAME}"
  exit 1
fi

log "SAML assertion obtained (${#SAML_RESPONSE} chars)."

# ---------------------------------------------------------------------------
# Step 3: Decode and display assertion
# ---------------------------------------------------------------------------
section "Step 3 — Decode SAML Assertion"

DECODED=$(echo "$SAML_RESPONSE" | python3 -c "
import sys, base64, re

saml_b64 = sys.stdin.read().strip()
# URL-decode then base64 decode
try:
    from urllib.parse import unquote
    saml_b64 = unquote(saml_b64)
except Exception:
    pass

try:
    xml = base64.b64decode(saml_b64 + '==').decode('utf-8', errors='replace')
    # Pretty-print key elements
    print('=== Issuer ===')
    m = re.search(r'<saml:Issuer[^>]*>([^<]+)</saml:Issuer>', xml)
    if m: print(' ', m.group(1))

    print()
    print('=== Subject (NameID) ===')
    m = re.search(r'<saml:NameID[^>]*>([^<]+)</saml:NameID>', xml)
    if m: print(' ', m.group(1))

    print()
    print('=== Attributes ===')
    attrs = re.findall(r'Name=\"([^\"]+)\".*?<saml:AttributeValue[^>]*>([^<]+)</saml:AttributeValue>', xml, re.DOTALL)
    for name, value in attrs:
        short = name.split('/')[-1]
        print(f'  {short}')
        print(f'    {value}')

    print()
    print('=== Conditions ===')
    m = re.search(r'<saml:Conditions\s+NotBefore=\"([^\"]+)\"\s+NotOnOrAfter=\"([^\"]+)\"', xml)
    if m:
        print(f'  NotBefore    : {m.group(1)}')
        print(f'  NotOnOrAfter : {m.group(2)}')
except Exception as e:
    print(f'Decode error: {e}')
    print('Raw (first 500 chars):', saml_b64[:500])
")

echo "$DECODED"

# ---------------------------------------------------------------------------
# Step 4: Exchange SAML assertion for AWS credentials
# ---------------------------------------------------------------------------
section "Step 4 — Exchange SAML for AWS Temporary Credentials"

info "Calling sts:AssumeRoleWithSAML..."
info "  RoleArn            : ${ROLE_ARN}"
info "  PrincipalArn       : ${IDP_ARN}"
info "  DurationSeconds    : 3600"

STS_OUTPUT=$(aws sts assume-role-with-saml \
  --role-arn "${ROLE_ARN}" \
  --principal-arn "${IDP_ARN}" \
  --saml-assertion "${SAML_RESPONSE}" \
  --duration-seconds 3600 \
  2>&1) || {
    echo -e "${RED}[✗] STS call failed:${NC}"
    echo "$STS_OUTPUT"
    exit 1
  }

ACCESS_KEY=$(echo "$STS_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['Credentials']['AccessKeyId'])")
SECRET_KEY=$(echo "$STS_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['Credentials']['SecretAccessKey'])")
SESSION_TOKEN=$(echo "$STS_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['Credentials']['SessionToken'])")
EXPIRY=$(echo "$STS_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['Credentials']['Expiration'])")
ASSUMED_ROLE=$(echo "$STS_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['AssumedRoleUser']['Arn'])")

# ---------------------------------------------------------------------------
# Step 5: Verify credentials work
# ---------------------------------------------------------------------------
section "Step 5 — Verify Temporary Credentials"

CALLER_IDENTITY=$(AWS_ACCESS_KEY_ID="$ACCESS_KEY" \
  AWS_SECRET_ACCESS_KEY="$SECRET_KEY" \
  AWS_SESSION_TOKEN="$SESSION_TOKEN" \
  aws sts get-caller-identity --output json)

echo "$CALLER_IDENTITY" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(f'  UserId  : {d[\"UserId\"]}')
print(f'  Account : {d[\"Account\"]}')
print(f'  Arn     : {d[\"Arn\"]}')
"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
section "Verification Complete"

echo -e "  ${GREEN}User${NC}           : ${USERNAME}"
echo -e "  ${GREEN}Role assumed${NC}   : ${ASSUMED_ROLE}"
echo -e "  ${GREEN}Expires${NC}        : ${EXPIRY}"
echo ""
echo "  Export these credentials to use the AWS CLI as ${USERNAME}:"
echo ""
echo "    export AWS_ACCESS_KEY_ID=${ACCESS_KEY}"
echo "    export AWS_SECRET_ACCESS_KEY=${SECRET_KEY}"
echo "    export AWS_SESSION_TOKEN=${SESSION_TOKEN}"
echo ""
log "SAML federation verified successfully for user '${USERNAME}' with role '${ROLE_NAME}'."