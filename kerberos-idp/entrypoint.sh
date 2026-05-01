#!/bin/bash
set -e

REALM="CORP.LOCAL"
DB_PATH="/var/lib/krb5kdc/principal"
MASTER_PASSWORD="${KDC_MASTER_PASSWORD:-kdc_master_password}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-admin_password}"

# Touch log files so tail doesn't fail before daemons write them
touch /var/log/krb5kdc.log /var/log/kadmind.log

# Initialize the KDB only on first run
if [ ! -f "$DB_PATH" ]; then
    echo "[KDC] Creating Kerberos database for realm: $REALM"
    kdb5_util create -r "$REALM" -P "$MASTER_PASSWORD" -s

    echo "[KDC] Adding admin/admin principal"
    kadmin.local -q "addprinc -pw $ADMIN_PASSWORD admin/admin@$REALM"

    echo "[KDC] Creating kadmind keytab"
    kadmin.local -q "ktadd -k /var/lib/krb5kdc/kadm5.keytab kadmin/admin@$REALM"
    kadmin.local -q "ktadd -k /var/lib/krb5kdc/kadm5.keytab kadmin/changepw@$REALM"

    echo "[KDC] Database initialized."
fi

echo "[KDC] Starting krb5kdc..."
krb5kdc

echo "[KDC] Starting kadmind..."
kadmind -nofork &

echo ""
echo "=========================================="
echo "  Kerberos KDC ready"
echo "  Realm     : $REALM"
echo "  Admin     : admin/admin@$REALM"
echo "  KDC port  : 88 (TCP/UDP)"
echo "  Admin port: 749 (TCP)"
echo "=========================================="

# Forward logs to stdout and block
tail -f /var/log/krb5kdc.log /var/log/kadmind.log
