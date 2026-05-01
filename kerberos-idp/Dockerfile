FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    krb5-kdc \
    krb5-admin-server \
    krb5-user \
    procps \
    && rm -rf /var/lib/apt/lists/*

# Kerberos config
COPY config/krb5.conf /etc/krb5.conf
COPY config/kdc.conf /etc/krb5kdc/kdc.conf
COPY config/kadm5.acl /etc/krb5kdc/kadm5.acl

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# KDC: 88 (TCP+UDP), kadmind admin: 749
EXPOSE 88/tcp 88/udp 749/tcp

ENTRYPOINT ["/entrypoint.sh"]