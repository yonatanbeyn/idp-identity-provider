#!/usr/bin/env bash
set -euo pipefail

CLIENT_CONTAINER="cassandra-kerberos-client"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

# ── Check client container ───────────────────────────────────────────────────
if ! docker ps --format '{{.Names}}' | grep -q "^${CLIENT_CONTAINER}$"; then
    error "Client container '${CLIENT_CONTAINER}' is not running. Run setup first:\n  ./setup-cassandra-kerberos.sh"
fi

# ── Write Python test script to a temp file and copy into container ──────────
TMPSCRIPT=$(mktemp /tmp/test_gssapi_XXXXX.py)
cat > "${TMPSCRIPT}" <<'PYEOF'
from cassandra.cluster import Cluster
from cassandra.auth import SaslAuthProvider, SaslAuthenticator
import sys

# cassandra-driver resolves contact_points to IPs, but GSSAPI needs the FQDN
# for the service principal lookup (cassandra/cassandra.corp.local@CORP.LOCAL).
# This custom provider forces the FQDN when building the GSSAPI token.
class FQDNSaslAuthProvider(SaslAuthProvider):
    def __init__(self, service_host, **sasl_kwargs):
        super().__init__(**sasl_kwargs)
        self.service_host = service_host

    def new_authenticator(self, host):
        return SaslAuthenticator(self.service_host, **self.sasl_kwargs)

auth_provider = FQDNSaslAuthProvider(
    service_host='cassandra.corp.local',
    service='cassandra',
    mechanism='GSSAPI',
    qops=['auth'],
)

cluster = Cluster(
    contact_points=['cassandra.corp.local'],
    port=9042,
    auth_provider=auth_provider,
)

try:
    session = cluster.connect()
    print("\n  Connected to Cassandra via Kerberos GSSAPI!")

    row = session.execute("SELECT release_version FROM system.local").one()
    print(f"  Cassandra version: {row.release_version}")

    row = session.execute("SELECT cluster_name FROM system.local").one()
    print(f"  Cluster name:      {row.cluster_name}")

    print("\n  Verification PASSED\n")
    sys.exit(0)
except Exception as e:
    print(f"\n  ERROR: {e}\n", file=sys.stderr)
    import traceback; traceback.print_exc()
    sys.exit(1)
finally:
    cluster.shutdown()
PYEOF
docker cp "${TMPSCRIPT}" "${CLIENT_CONTAINER}:/tmp/test_gssapi.py"
rm -f "${TMPSCRIPT}"

# ── 1. kinit as alice ────────────────────────────────────────────────────────
info "Obtaining Kerberos ticket for alice@CORP.LOCAL..."
# Use printf with \041 (octal for '!') to avoid bash history expansion
docker exec "${CLIENT_CONTAINER}" bash -c \
    "printf 'Alice@1234\041' | kinit alice@CORP.LOCAL"

# ── 2. klist ─────────────────────────────────────────────────────────────────
info "Current Kerberos tickets:"
docker exec "${CLIENT_CONTAINER}" klist

# ── 3. Connect to Cassandra via GSSAPI and run queries ───────────────────────
info "Connecting to Cassandra with GSSAPI authentication..."
docker exec "${CLIENT_CONTAINER}" python3 /tmp/test_gssapi.py

# ── 4. kdestroy ──────────────────────────────────────────────────────────────
info "Destroying Kerberos tickets..."
docker exec "${CLIENT_CONTAINER}" kdestroy

info "Done."
