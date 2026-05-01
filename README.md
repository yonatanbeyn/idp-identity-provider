# Keycloak → AWS SAML Identity Provider Setup

A complete, runnable setup that configures Keycloak as a SAML 2.0 Identity Provider
for AWS IAM federation, with two demo users (one role vs. multiple roles).

---

## Architecture

```
Browser / CLI
     │
     ▼ (SAML 2.0 Authn Request)
┌─────────────┐        SAML Assertion        ┌─────────────────────────┐
│  Keycloak   │ ───────────────────────────► │  AWS signin.aws.amazon  │
│  (IdP)      │                              │  .com/saml              │
│  port 8080  │                              └────────────┬────────────┘
└─────────────┘                                           │ sts:AssumeRoleWithSAML
                                                          ▼
                                                 ┌────────────────┐
                                                 │   AWS IAM      │
                                                 │   Temporary    │
                                                 │   Credentials  │
                                                 └────────────────┘
```

---

## Files

| File | Purpose |
|------|---------|
| `docker-compose.yml` | Keycloak 24 + PostgreSQL 16 |
| `setup-keycloak.sh` | Creates realm, SAML client, users, roles |
| `setup-aws.sh` | Registers SAML IdP in AWS IAM, creates IAM roles |
| `verify-saml.sh` | Obtains SAML assertion and exchanges it for AWS credentials |

---

## Prerequisites

- Docker & Docker Compose
- AWS CLI configured (`aws configure` or env vars)
- `python3` (for JSON parsing and base64 decoding)
- IAM permissions: `iam:CreateSAMLProvider`, `iam:CreateRole`, `iam:AttachRolePolicy`

---

## Step-by-Step

### 1. Start Keycloak

```bash
docker compose up -d
```

Wait ~30 seconds for Keycloak to be healthy:

```bash
docker compose ps         # both containers should be "healthy"
curl http://localhost:8080/health/ready
```

### 2. Configure Keycloak

```bash
chmod +x setup-keycloak.sh
./setup-keycloak.sh
```

This creates:

| Object | Details |
|--------|---------|
| Realm | `aws-saml` |
| SAML Client | `urn:amazon:webservices` |
| Roles | `ADFS_ReadOnly`, `ADFS_Admin` |
| User **alice** | password `Alice@1234!` → **1 role**: `ADFS_ReadOnly` |
| User **bob** | password `Bob@1234!` → **2 roles**: `ADFS_ReadOnly` + `ADFS_Admin` |
| Metadata | `./keycloak-idp-metadata.xml` |

### 3. Register IdP in AWS

```bash
chmod +x setup-aws.sh
./setup-aws.sh
```

This creates:

| Object | Details |
|--------|---------|
| SAML Provider | `arn:aws:iam::<account>:saml-provider/KeycloakIDP` |
| IAM Role | `KeycloakReadOnly` — trust policy allows the IdP; attached `ReadOnlyAccess` |
| IAM Role | `KeycloakAdmin` — trust policy allows the IdP; attached `AdministratorAccess` |

The script also **updates the Keycloak role descriptions** with the real ARNs so that
SAML assertions contain the correct `Role` attributes.

### 4. Verify SAML Federation

```bash
chmod +x verify-saml.sh

# alice — single role
./verify-saml.sh alice ADFS_ReadOnly

# bob — first role
./verify-saml.sh bob ADFS_ReadOnly

# bob — second role
./verify-saml.sh bob ADFS_Admin
```

Each run:
1. Authenticates to Keycloak
2. Decodes the SAML assertion and prints roles/attributes
3. Calls `sts:AssumeRoleWithSAML`
4. Prints the temporary AWS credentials
5. Calls `sts:GetCallerIdentity` to confirm the assumed role ARN

---

## User → Role Mapping

```
alice  ──►  ADFS_ReadOnly  ──►  KeycloakReadOnly (ReadOnlyAccess)

bob    ──►  ADFS_ReadOnly  ──►  KeycloakReadOnly (ReadOnlyAccess)
       └──►  ADFS_Admin    ──►  KeycloakAdmin    (AdministratorAccess)
```

When bob logs in via the AWS Console SAML endpoint with multiple roles, AWS
presents a **role selection screen** where he can choose which role to assume.

---

## How SAML Attributes Work

AWS requires two SAML attributes in the assertion:

| SAML Attribute | Value |
|----------------|-------|
| `https://aws.amazon.com/SAML/Attributes/Role` | `<role-arn>,<idp-arn>` (one per role) |
| `https://aws.amazon.com/SAML/Attributes/RoleSessionName` | The user's username |

Keycloak's **Role Mapper** emits one `Role` attribute value per client role assigned
to the user. The role's **description** field holds the `<role-arn>,<idp-arn>` string.

---

## Keycloak URLs

| URL | Purpose |
|-----|---------|
| `http://localhost:8080` | Keycloak home |
| `http://localhost:8080/admin` | Admin console (admin / admin_password) |
| `http://localhost:8080/realms/aws-saml` | The aws-saml realm |
| `http://localhost:8080/realms/aws-saml/account` | User account page |

---

## Browser-Based Login (AWS Console)

AWS IAM SAML federation is **IdP-initiated only** — the user always starts at Keycloak.
`https://signin.aws.amazon.com/saml` is the **ACS (Assertion Consumer Service)** endpoint where
Keycloak POSTs the signed assertion; opening it directly in a browser returns an error because
AWS has no way to know which of the thousands of registered SAML providers to redirect you to.

**Entry URL:**

```
http://localhost:8080/realms/aws-saml/protocol/saml/clients/amazon-aws
```

> The path uses the SSO name `amazon-aws`, **not** the client ID `urn:amazon:webservices` — using the client ID returns "Client not found".

### Login credentials

| User | Password | Result |
|------|----------|--------|
| `alice` | `Alice@1234!` | Lands directly in AWS Console (single role: ReadOnly) |
| `bob` | `Bob@1234!` | Sees a **role picker** — chooses ReadOnly or Admin |

### Why bob gets a role picker

His SAML assertion contains two `Role` attribute values:

```xml
<saml:Attribute Name="https://aws.amazon.com/SAML/Attributes/Role">
  <saml:AttributeValue>
    arn:aws:iam::<ACCOUNT_ID>:role/KeycloakReadOnly,arn:aws:iam::<ACCOUNT_ID>:saml-provider/KeycloakIDP
  </saml:AttributeValue>
  <saml:AttributeValue>
    arn:aws:iam::<ACCOUNT_ID>:role/KeycloakAdmin,arn:aws:iam::<ACCOUNT_ID>:saml-provider/KeycloakIDP
  </saml:AttributeValue>
</saml:Attribute>
<saml:Attribute Name="https://aws.amazon.com/SAML/Attributes/RoleSessionName">
  <saml:AttributeValue>bob</saml:AttributeValue>
</saml:Attribute>
```

Alice has only one `AttributeValue` under `Role` — AWS skips the picker and assumes it directly.

---

## Teardown

```bash
# Stop and remove containers + volume
docker compose down -v

# Remove AWS resources
aws iam detach-role-policy --role-name KeycloakReadOnly --policy-arn arn:aws:iam::aws:policy/ReadOnlyAccess
aws iam detach-role-policy --role-name KeycloakAdmin    --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
aws iam delete-role --role-name KeycloakReadOnly
aws iam delete-role --role-name KeycloakAdmin
aws iam delete-saml-provider --saml-provider-arn arn:aws:iam::<ACCOUNT_ID>:saml-provider/KeycloakIDP
```

---

## Admin Console

| URL | Credentials |
|-----|-------------|
| `http://localhost:8080/admin` | `admin` / `admin_password` |

After login, switch to the **`aws-saml`** realm from the top-left dropdown.

### "HTTPS required" error

Keycloak sets `sslRequired=ALL` if you ever access it via a non-localhost URL.
Fix it with the admin CLI from inside the container:

```bash
# Authenticate
docker exec keycloak /opt/keycloak/bin/kcadm.sh config credentials \
  --server http://localhost:8080 \
  --realm master \
  --user admin \
  --password admin_password

# Disable HTTPS requirement on both realms
docker exec keycloak /opt/keycloak/bin/kcadm.sh update realms/master   -s sslRequired=NONE
docker exec keycloak /opt/keycloak/bin/kcadm.sh update realms/aws-saml -s sslRequired=NONE
```

Refresh the browser — the admin console will load over HTTP.

---

### Enabling HTTPS (optional)

To serve Keycloak over HTTPS with a self-signed certificate:

**1. Generate a self-signed cert:**

```bash
mkdir -p certs
openssl req -x509 -newkey rsa:4096 -days 365 -nodes \
  -keyout certs/tls.key \
  -out    certs/tls.crt \
  -subj "/CN=localhost"
```

**2. Update `docker-compose.yml`** — mount the cert and switch to HTTPS mode:

```yaml
services:
  keycloak:
    environment:
      KC_HTTPS_CERTIFICATE_FILE: /opt/keycloak/certs/tls.crt
      KC_HTTPS_CERTIFICATE_KEY_FILE: /opt/keycloak/certs/tls.key
      KC_HTTP_ENABLED: "true"          # keep HTTP on 8080 for health checks
      KC_HTTPS_PORT: "8443"
    ports:
      - "8080:8080"
      - "8443:8443"
    volumes:
      - ./certs/tls.crt:/opt/keycloak/certs/tls.crt:ro
      - ./certs/tls.key:/opt/keycloak/certs/tls.key:ro
```

**3. Restart:**

```bash
docker compose up -d --force-recreate keycloak
```

**4. Re-enable SSL requirement on the realm:**

```bash
docker exec keycloak /opt/keycloak/bin/kcadm.sh config credentials \
  --server http://localhost:8080 --realm master \
  --user admin --password admin_password

docker exec keycloak /opt/keycloak/bin/kcadm.sh update realms/master   -s sslRequired=EXTERNAL
docker exec keycloak /opt/keycloak/bin/kcadm.sh update realms/aws-saml -s sslRequired=EXTERNAL
```

Admin console is now at **`https://localhost:8443/admin`** (accept the self-signed cert warning).

> **`sslRequired` values:**
> - `NONE` — HTTP allowed everywhere (dev only)
> - `EXTERNAL` — HTTPS required for non-localhost requests (recommended)
> - `ALL` — HTTPS required for all requests including localhost

---

## Troubleshooting

| Problem | Fix |
|---------|-----|
| Keycloak not starting | `docker compose logs keycloak` — wait for "Running the server" |
| "HTTPS required" on admin page | Run the `kcadm.sh` commands above to set `sslRequired=NONE` |
| `sts:AssumeRoleWithSAML` fails with `InvalidIdentityToken` | Ensure role description ARNs match exactly |
| AWS says "Role not authorized for SAML" | Check trust policy `SAML:aud` condition equals `https://signin.aws.amazon.com/saml` |
| verify-saml.sh can't extract SAMLResponse | Use browser DevTools (see manual method in script output) |
| Multiple roles but no role picker | Set `saml.multivalued.roles=false` in client config and ensure multiple attribute values |