#!/usr/bin/env python3
"""
Connect to Kerberos-secured Cassandra from the Mac host.

One-time setup
--------------
1. Add hostname to /etc/hosts (requires sudo):
       sudo bash -c 'echo "127.0.0.1 cassandra.corp.local" >> /etc/hosts'

2. Install Python dependencies:
       pip3 install cassandra-driver kerberos
       pip3 install git+https://github.com/thobbs/pure-sasl.git

Each session
------------
    export KRB5_CONFIG="$(pwd)/krb5-host.conf"
    kinit alice@CORP.LOCAL          # password: Alice@1234!
    python3 connect-from-host.py
    kdestroy                        # clean up when done
"""

from cassandra.cluster import Cluster
from cassandra.auth import SaslAuthProvider, SaslAuthenticator
import sys


# cassandra-driver resolves the hostname to an IP before passing it to puresasl.
# GSSAPI needs the FQDN to build the correct service principal, so we override it.
class FQDNSaslAuthProvider(SaslAuthProvider):
    def __init__(self, service_host, **sasl_kwargs):
        super().__init__(**sasl_kwargs)
        self.service_host = service_host

    def new_authenticator(self, host):
        return SaslAuthenticator(self.service_host, **self.sasl_kwargs)


auth_provider = FQDNSaslAuthProvider(
    service_host="cassandra.corp.local",
    service="cassandra",
    mechanism="GSSAPI",
    qops=["auth"],
)

cluster = Cluster(
    contact_points=["cassandra.corp.local"],
    port=9042,
    auth_provider=auth_provider,
)

try:
    session = cluster.connect()
    print("\nConnected to Cassandra via Kerberos GSSAPI!")

    row = session.execute("SELECT release_version FROM system.local").one()
    print(f"  Cassandra version : {row.release_version}")

    row = session.execute("SELECT cluster_name FROM system.local").one()
    print(f"  Cluster name      : {row.cluster_name}")

    rows = session.execute("SELECT role, can_login FROM system_auth.roles")
    print(f"  Roles in cluster  : {[r.role for r in rows]}")

    print("\nVerification PASSED\n")

except Exception as e:
    print(f"\nERROR: {e}", file=sys.stderr)
    sys.exit(1)
finally:
    cluster.shutdown()
