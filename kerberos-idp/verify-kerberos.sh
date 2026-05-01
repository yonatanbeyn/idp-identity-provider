#!/bin/bash
# verify-kerberos.sh — Verify Kerberos tickets via the client container
set -e

REALM="CORP.LOCAL"
CLIENT="kerberos-client"

echo "=== Kerberos Verification: $REALM ==="
echo ""

# ─── kinit as alice ──────────────────────────────────────────────────────────
echo "[1/4] kinit as alice@$REALM..."
docker exec "$CLIENT" bash -c "echo 'Alice@1234!' | kinit alice@$REALM"
echo "      Ticket granted."

# ─── klist ───────────────────────────────────────────────────────────────────
echo "[2/4] klist:"
docker exec "$CLIENT" klist

# ─── kvno — request a service ticket ─────────────────────────────────────────
echo ""
echo "[3/4] Requesting service ticket for HTTP/client.corp.local@$REALM..."
docker exec "$CLIENT" kvno "HTTP/client.corp.local@$REALM" && echo "      Service ticket obtained."

# ─── klist again to show both tickets ────────────────────────────────────────
echo ""
echo "[4/4] Final klist (TGT + service ticket):"
docker exec "$CLIENT" klist

# ─── destroy ticket cache ────────────────────────────────────────────────────
docker exec "$CLIENT" kdestroy
echo ""
echo "Ticket cache destroyed."
echo ""
echo "========================================"
echo "  Kerberos is working correctly!"
echo "  Realm: $REALM"
echo "========================================"