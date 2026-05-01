# Kerberos IdP — CORP.LOCAL

MIT Kerberos KDC running in Docker. Realm: **CORP.LOCAL**, KDC on port **88**.

---

## Project Structure

```
kerberos-idp/
├── Dockerfile            — debian:bookworm-slim + MIT Kerberos + procps
├── docker-compose.yml    — kdc + client services
├── entrypoint.sh         — DB init, krb5kdc + kadmind startup
├── krb5-host.conf        — krb5 config for running kinit from your Mac
├── setup-kerberos.sh     — creates principals and exports keytabs
├── verify-kerberos.sh    — end-to-end kinit / klist / kvno test
├── keytabs/              — exported keytab files (created by setup)
└── config/
    ├── krb5.conf         — client-side Kerberos config (inside containers)
    ├── kdc.conf          — KDC config (ports, enctypes, log paths)
    └── kadm5.acl         — admin ACL (*/admin@CORP.LOCAL gets full access)
```

---

## Quick Start

### 1. Start the KDC

```bash
cd kerberos-idp
docker compose up -d --build
```

Two containers start:

| Container | Role | Ports |
|---|---|---|
| `kerberos-kdc` | MIT KDC + kadmind | 88/tcp, 88/udp, 749/tcp |
| `kerberos-client` | Test client (krb5 tools) | — |

Check status:

```bash
docker compose ps
docker logs kerberos-kdc
```

### 2. Create Principals and Keytabs

```bash
./setup-kerberos.sh
```

Creates the following principals:

| Principal | Password | Type |
|---|---|---|
| `admin/admin@CORP.LOCAL` | `admin_password` | KDC admin |
| `alice@CORP.LOCAL` | `Alice@1234!` | user |
| `bob@CORP.LOCAL` | `Bob@1234!` | user |
| `svc_http@CORP.LOCAL` | `Svc@1234!` | service account |
| `HTTP/client.corp.local@CORP.LOCAL` | random | SPN (web apps) |
| `host/client.corp.local@CORP.LOCAL` | random | host SPN |

Keytabs are exported to `./keytabs/`:
- `keytabs/http.keytab` — for `HTTP/client.corp.local`
- `keytabs/host.keytab` — for `host/client.corp.local`

### 3. Verify Everything Works

```bash
./verify-kerberos.sh
```

Runs inside the client container: `kinit alice` → `klist` → `kvno` service ticket → `kdestroy`.

---

## How Realm Mapping Works

`@CORP.LOCAL` is resolved entirely through `krb5.conf` — no `/etc/hosts` changes, no `~/.ssh/known_hosts` involvement.

```
alice@CORP.LOCAL
  │
  ├─ [domain_realm]   *.corp.local → CORP.LOCAL
  ├─ [realms]         CORP.LOCAL { kdc = kdc:88 }
  └─ Docker DNS       "kdc" → 172.22.0.2 (via hostname alias in compose)
```

Inside containers, `config/krb5.conf` is used.
From your Mac, `krb5-host.conf` (pointing to `localhost:88`) is used instead.

---

## Running kinit from Your Mac

macOS ships with Heimdal `kinit` — no installation needed. Port 88 is already mapped to localhost.

> **Am I still connecting to the KDC in the container?**
> Yes. `krb5-host.conf` only tells your Mac's `kinit` *where* the KDC is (`localhost:88` instead of `kdc:88`).
> The actual authentication — database lookup, ticket signing, everything — still happens inside the container.
> Your Mac sends the request over the Docker port mapping and receives a ticket back.
>
> ```
> Your Mac terminal
>   │
>   KRB5_CONFIG=./krb5-host.conf
>   │   └─ CORP.LOCAL { kdc = localhost:88 }
>   │
>   /usr/bin/kinit  (macOS Heimdal, pre-installed)
>   │
>   TCP/UDP → localhost:88
>   │
>   Docker port mapping  ("88:88/tcp" + "88:88/udp" in docker-compose.yml)
>   │
>   kerberos-kdc container → krb5kdc process
> ```

```bash
# kinit — do NOT modify /etc/krb5.conf, use KRB5_CONFIG instead
KRB5_CONFIG=./krb5-host.conf kinit alice@CORP.LOCAL
# password: Alice@1234!

# show ticket
KRB5_CONFIG=./krb5-host.conf klist

# request a service ticket
KRB5_CONFIG=./krb5-host.conf kvno HTTP/client.corp.local@CORP.LOCAL

# destroy ticket cache
KRB5_CONFIG=./krb5-host.conf kdestroy
```

To avoid typing `KRB5_CONFIG=...` every time, export it in your shell:

```bash
export KRB5_CONFIG=$(pwd)/krb5-host.conf

kinit alice@CORP.LOCAL
klist
kdestroy
```

---

## Running kinit Inside the Client Container

```bash
# open a shell in the client container
docker exec -it kerberos-client bash

# then inside:
kinit alice@CORP.LOCAL        # password: Alice@1234!
klist -e -f                   # show ticket + encryption type + flags
kvno HTTP/client.corp.local@CORP.LOCAL
kdestroy
```

---

## KDC Admin Operations

All admin commands run via `kadmin.local` inside the KDC container (no password needed as root).

```bash
# list all principals
docker exec kerberos-kdc kadmin.local -q 'listprincs'

# add a new user
docker exec kerberos-kdc kadmin.local -q 'addprinc -pw MyPass123 newuser@CORP.LOCAL'

# change a password  (use single quotes to preserve special chars like !)
docker exec kerberos-kdc kadmin.local -q 'cpw -pw NewPass@1! alice@CORP.LOCAL'

# inspect a principal
docker exec kerberos-kdc kadmin.local -q 'getprinc alice@CORP.LOCAL'

# delete a principal
docker exec kerberos-kdc kadmin.local -q 'delprinc newuser@CORP.LOCAL'

# export a keytab for a service principal
docker exec kerberos-kdc kadmin.local -q 'ktadd -k /tmp/my.keytab HTTP/myservice.corp.local@CORP.LOCAL'
docker cp kerberos-kdc:/tmp/my.keytab ./keytabs/my.keytab
```

---

## Persistence

KDC data is stored in a Docker volume (`kdc_data`) mounted at `/var/lib/krb5kdc/` inside the container. This includes:

- `principal` — the KDB database
- `.k5.CORP.LOCAL` — master key stash file
- `kadm5.keytab` — kadmind keytab

The database survives container restarts. To wipe and start fresh:

```bash
docker compose down -v   # -v removes the volume
docker compose up -d --build
./setup-kerberos.sh
```

---

## Healthcheck

The KDC container has a healthcheck that verifies both `krb5kdc` and `kadmind` are running:

```bash
pgrep krb5kdc > /dev/null && pgrep kadmind > /dev/null
```

Check health status:

```bash
docker inspect kerberos-kdc --format '{{.State.Health.Status}}'
```

---

## Ports

| Port | Protocol | Service |
|---|---|---|
| `88` | TCP + UDP | KDC (ticket granting) |
| `749` | TCP | kadmind (admin) |

---

## Realm Configuration

| Setting | Value |
|---|---|
| Realm | `CORP.LOCAL` |
| KDC hostname (internal) | `kdc:88` |
| KDC hostname (from Mac) | `localhost:88` |
| Ticket lifetime | 10 hours |
| Renewable lifetime | 7 days |
| Encryption types | `aes256-cts-hmac-sha1-96`, `aes128-cts-hmac-sha1-96` |
| Preauthentication | Required |