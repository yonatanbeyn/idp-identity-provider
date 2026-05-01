#!/bin/bash
# setup-kerberos.sh — Create Kerberos principals and export keytabs
# Requires: docker compose up -d kdc (and KDC healthy)
set -e

REALM="CORP.LOCAL"
KDC_CONTAINER="kerberos-kdc"
ADMIN_PASSWORD="admin_password"

KADMIN="docker exec $KDC_CONTAINER kadmin.local -q"

echo "=== Kerberos Realm: $REALM ==="
echo ""

# ─── Wait for KDC ───────────────────────────────────────────────────────────
echo "[1/5] Waiting for KDC to be healthy..."
until docker exec "$KDC_CONTAINER" pgrep krb5kdc > /dev/null 2>&1; do
    echo "  KDC not ready yet, retrying..."
    sleep 3
done
echo "      KDC is up."

# ─── User principals ─────────────────────────────────────────────────────────
echo "[2/5] Creating user principals..."

$KADMIN "addprinc -pw Alice@1234! alice@$REALM" 2>/dev/null || echo "  alice already exists"
$KADMIN "addprinc -pw Bob@1234!   bob@$REALM"   2>/dev/null || echo "  bob already exists"
$KADMIN "addprinc -pw Svc@1234!   svc_http@$REALM" 2>/dev/null || echo "  svc_http already exists"

echo "      Principals created:"
echo "        alice@$REALM      (pw: Alice@1234!)"
echo "        bob@$REALM        (pw: Bob@1234!)"
echo "        svc_http@$REALM   (pw: Svc@1234!)  ← service account"

# ─── Service principals ───────────────────────────────────────────────────────
echo "[3/5] Creating service principals (HTTP/host SPNs)..."

$KADMIN "addprinc -randkey HTTP/client.corp.local@$REALM"   2>/dev/null || echo "  HTTP SPN already exists"
$KADMIN "addprinc -randkey host/client.corp.local@$REALM"   2>/dev/null || echo "  host SPN already exists"

# ─── Export keytabs ──────────────────────────────────────────────────────────
echo "[4/5] Exporting keytabs..."
mkdir -p keytabs

# HTTP service keytab (used by web apps that accept Kerberos tickets)
$KADMIN "ktadd -k /tmp/http.keytab HTTP/client.corp.local@$REALM"
docker cp "$KDC_CONTAINER":/tmp/http.keytab keytabs/http.keytab

# host keytab
$KADMIN "ktadd -k /tmp/host.keytab host/client.corp.local@$REALM"
docker cp "$KDC_CONTAINER":/tmp/host.keytab keytabs/host.keytab

echo "      Keytabs saved to ./keytabs/"

# ─── Summary ─────────────────────────────────────────────────────────────────
echo ""
echo "[5/5] Listing all principals:"
$KADMIN "listprincs"

echo ""
echo "========================================"
echo "  Setup complete!"
echo "  Realm     : $REALM"
echo "  KDC host  : localhost:88"
echo ""
echo "  Test with verify-kerberos.sh"
echo "========================================"
