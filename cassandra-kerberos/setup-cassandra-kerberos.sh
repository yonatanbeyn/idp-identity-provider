#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KDC_CONTAINER="kerberos-kdc"
CASSANDRA_CONTAINER="cassandra-kerberized"
SERVICE_PRINCIPAL="cassandra/cassandra.corp.local@CORP.LOCAL"
KEYTAB_PATH="${SCRIPT_DIR}/keytabs/cassandra.keytab"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()    { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

wait_for_cassandra() {
    local max_wait="${1:-180}"
    local elapsed=0
    info "Waiting for Cassandra (up to ${max_wait}s)..."
    while [ $elapsed -lt $max_wait ]; do
        if docker exec "${CASSANDRA_CONTAINER}" nodetool status 2>/dev/null | grep -q "^UN"; then
            info "Cassandra is UP and NORMAL."
            return 0
        fi
        echo -n "."
        sleep 10
        elapsed=$((elapsed + 10))
    done
    echo ""
    warn "Cassandra did not reach UN status within ${max_wait}s."
    docker logs "${CASSANDRA_CONTAINER}" | tail -20
    exit 1
}

# ── 1. Check KDC is running ──────────────────────────────────────────────────
info "Checking KDC container..."
if ! docker ps --format '{{.Names}}' | grep -q "^${KDC_CONTAINER}$"; then
    error "KDC container '${KDC_CONTAINER}' is not running.\n  cd ../kerberos-idp && docker compose up -d"
fi
docker exec "${KDC_CONTAINER}" bash -c 'pgrep krb5kdc > /dev/null' \
    || error "krb5kdc process not found in KDC container."
info "KDC is healthy."

# ── 2. Create service principal (skip if already exists) ─────────────────────
info "Creating service principal: ${SERVICE_PRINCIPAL}"
EXISTING=$(docker exec "${KDC_CONTAINER}" kadmin.local -q "getprinc ${SERVICE_PRINCIPAL}" 2>&1 || true)
if echo "${EXISTING}" | grep -q "Principal:"; then
    info "  Principal already exists — skipping creation."
else
    docker exec "${KDC_CONTAINER}" kadmin.local -q \
        "addprinc -randkey ${SERVICE_PRINCIPAL}" 2>&1 | grep -v "^$" || true
fi

# ── 3. Export keytab (skip if already exists) ────────────────────────────────
info "Exporting keytab..."
mkdir -p "${SCRIPT_DIR}/keytabs"

if [ ! -f "${KEYTAB_PATH}" ]; then
    docker exec "${KDC_CONTAINER}" bash -c \
        "rm -f /tmp/cassandra.keytab && kadmin.local -q 'ktadd -k /tmp/cassandra.keytab ${SERVICE_PRINCIPAL}'"
    docker cp "${KDC_CONTAINER}:/tmp/cassandra.keytab" "${KEYTAB_PATH}"
    docker exec "${KDC_CONTAINER}" rm -f /tmp/cassandra.keytab
    chmod 640 "${KEYTAB_PATH}"
    info "Keytab saved to ${KEYTAB_PATH}"
else
    info "Keytab already exists — skipping export."
fi

# ── 4. Start Cassandra (with AllowAllAuthenticator — image default) ──────────
info "Starting Cassandra..."
cd "${SCRIPT_DIR}"
docker compose up -d cassandra
wait_for_cassandra 180
echo ""
sleep 5  # let CQL port settle

# ── 5. Insert Kerberos roles directly into system_auth ───────────────────────
info "Inserting Kerberos roles into system_auth.roles..."
docker exec "${CASSANDRA_CONTAINER}" cqlsh -e "
INSERT INTO system_auth.roles (role, can_login, is_superuser, member_of, salted_hash)
VALUES ('alice', true, false, null, null);
INSERT INTO system_auth.roles (role, can_login, is_superuser, member_of, salted_hash)
VALUES ('bob', true, false, null, null);
" 2>&1 | grep -v "^$" || true

# Verify roles
ROLES=$(docker exec "${CASSANDRA_CONTAINER}" cqlsh -e "SELECT role FROM system_auth.roles;" 2>&1)
for role in "alice" "bob"; do
    if echo "${ROLES}" | grep -q "${role}"; then
        info "  Role created: ${role}"
    else
        warn "  Role may be missing: ${role}"
    fi
done

# ── 6. Switch to KerberosAuthenticator and restart ───────────────────────────
info "Enabling KerberosAuthenticator..."
docker exec "${CASSANDRA_CONTAINER}" sed -i \
    's/^authenticator:.*/authenticator: com.instaclustr.cassandra.auth.KerberosAuthenticator/' \
    /etc/cassandra/cassandra.yaml

docker exec "${CASSANDRA_CONTAINER}" grep "^authenticator" /etc/cassandra/cassandra.yaml

info "Restarting Cassandra with KerberosAuthenticator..."
docker restart "${CASSANDRA_CONTAINER}"
wait_for_cassandra 180
echo ""

# ── 7. Start client container ────────────────────────────────────────────────
info "Starting client container..."
docker compose up -d client

# ── Done ─────────────────────────────────────────────────────────────────────
echo ""
info "Setup complete!"
echo ""
echo "  Cassandra (Kerberos-secured): localhost:9042"
echo "  Service principal:            ${SERVICE_PRINCIPAL}"
echo "  Kerberos roles:               alice, bob (mapped from alice@CORP.LOCAL, bob@CORP.LOCAL)"
echo ""
echo "  Next: run ./verify-cassandra-kerberos.sh"
