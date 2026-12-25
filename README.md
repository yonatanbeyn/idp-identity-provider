# AWS Access Portal (self-service, admin-approved)

Keycloak is the SAML identity provider for AWS, and a Spring Boot portal handles who gets
which role. The admin only creates IAM roles in AWS. Users sign up, request roles, and
once the admin approves, they sign in to AWS and pick from every role they hold.

The portal lives in [`access-portal/`](access-portal/). The original static demo (realm
`aws-saml`, provider `KeycloakIDP`, users alice and bob) is still in the repository root
and still works; see [Original static demo](#original-static-demo) at the end. The two
setups use separate realms and separate IAM SAML providers, so they don't affect each
other.

## How it works

```
 user ──register/login (OIDC)──▶ Keycloak realm "aws-portal" ◀──service account── Portal (Spring Boot :8081)
   │                                    │                                           │  ▲
   │  "Sign in to AWS"                  │ SAML assertion with                       │  │ iam:ListRoles
   └──────────────▶ /protocol/saml/clients/amazon-aws                               │  │ (roles trusting
                                        │ Role = every approved "roleArn,providerArn"│  │  KeycloakPortalIDP)
                                        ▼                                           ▼  │
                               AWS sign-in → role picker                     Postgres (requests)  AWS IAM
```

1. **Admin creates a role in AWS.** Its trust policy allows `sts:AssumeRoleWithSAML` from
   `arn:aws:iam::<acct>:saml-provider/KeycloakPortalIDP`. Any role like that shows up in
   the portal dropdown. No portal configuration is needed.
2. **User self-registers** on the Keycloak login page, signs in to the portal, picks a
   role from the dropdown, gives a reason and submits.
3. **Admin** (anyone with the realm role `portal-admin`) approves or rejects the request
   at `/admin`. Approving appends `roleArn,providerArn` to the user's `awsRoles` attribute
   in Keycloak. Revoking removes it.
4. **User clicks "Sign in to the AWS Console".** Keycloak runs IdP-initiated SSO and the
   AWSRole mapper emits one `https://aws.amazon.com/SAML/Attributes/Role` value per
   approved role. AWS shows its role picker when there is more than one. Changes apply at
   the next AWS sign-in; the user doesn't need to sign out of the portal.

Users can't grant themselves roles. `awsRoles` is an unmanaged attribute with the policy
`ADMIN_EDIT`, so only the portal's service account can write it. That account holds only
`view-users`, `manage-users` and `query-users`.

## Flow in detail

There are six parties:
- **User:** the user's browser
- **Admin:** the admin's browser
- **Portal:** the Spring app on :8081
- **Keycloak:** the `aws-portal` realm on :8080
- **DB:** the portal's Postgres on :5433
- **AWS:** IAM, the AWS sign-in page and STS

### Big picture

```
                         ┌──────────────────────────────────────────────┐
                         │            KEYCLOAK  (realm aws-portal)      │
   ┌────────┐  login /   │  • login + Register pages, passwords, SSO    │   signed SAML      ┌──────────────┐
   │  USER  │──register─▶│  • users + awsRoles attribute                │──assertion────────▶│     AWS      │
   │browser │◀──────────▶│  • OIDC client  "access-portal"              │  (all approved     │ sign-in page │
   └───┬────┘            │  • SAML client  "urn:amazon:webservices"     │   roles)           │ STS / IAM    │
       │                 └───────▲───────────────────────▲──────────────┘                    └──────▲───────┘
       │ request access          │ OIDC: who is this?    │ Admin API: write awsRoles                │
       ▼                         │                       │ (on approve / revoke)                    │ iam:ListRoles
   ┌──────────────────────────────┴───────────────────────┴───────┐                                 │ (dropdown)
   │                  PORTAL  (Spring Boot :8081)                 │─────────────────────────────────┘
   │  dropdown · requests · approve / reject / revoke             │
   └───────────────▲──────────────────────────────┬───────────────┘
                   │ approve / reject / revoke    │ store requests
              ┌────┴────┐                    ┌────▼────┐
              │  ADMIN  │                    │   DB    │
              │ browser │                    │Postgres │
              └─────────┘                    └─────────┘
```

### Phase 0: one-time setup (scripts)

```
 Operator            setup scripts               Keycloak                    AWS IAM
    │ setup-portal-realm.sh │                        │                          │
    │──────────────────────▶│ create realm, clients, │                          │
    │                       │ mappers, portaladmin ─▶│                          │
    │                       │◀── realm SAML metadata ┤                          │
    │ setup-aws-provider.sh │                        │                          │
    │──────────────────────▶│ create SAML provider KeycloakPortalIDP ──────────▶│
    │                       │   (uploads that metadata = Keycloak's signing cert)
```

### Phase 1: the admin creates a role in AWS (the only thing the admin does in AWS)

```
 Admin                                                        AWS IAM
   │  create role "PortalReadOnly"                               │
   │  trust policy: Federated = KeycloakPortalIDP,               │
   │                Action    = sts:AssumeRoleWithSAML  ────────▶│
```

### Phase 2: the user registers and signs in to the portal

```
 User                 Portal                  Keycloak
  │ GET /               │                        │
  │────────────────────▶│ not signed in          │
  │◀── 302 to Keycloak ─┤                        │
  │ login page → click Register, fill form ─────▶│ create user "genet"
  │◀────────────── 302 back with code ───────────┤
  │ GET /login/oauth2/code?code=… ──▶│           │
  │                     │ exchange code ────────▶│
  │                     │◀── ID token (sub, username, roles) ┤
  │◀── "My access" page ┤                        │
```

The portal never sees the password. It only receives the token from Keycloak.

### Phase 3: the user requests a role

```
 User                 Portal                    AWS IAM              DB
  │ (page load)         │ iam:ListRoles ───────────▶│                  │
  │                     │◀── roles; keep those whose trust policy      │
  │                     │    names KeycloakPortalIDP                   │
  │◀── dropdown: PortalReadOnly, PortalViewOnly                         │
  │ submit PortalReadOnly + reason ──▶│                                 │
  │                     │ INSERT request (PENDING) ───────────────────▶│
  │◀── "Requested…" ────┤                                               │
```

### Phase 4: the admin approves

```
 Admin                Portal                    Keycloak                 DB
  │ sign in (same OIDC flow; token has role portal-admin)                 │
  │ GET /admin ────────▶│ SELECT pending ─────────────────────────────────▶│
  │◀── pending list ────┤                                                  │
  │ Approve #7 ────────▶│ re-check role still trusted (IAM)                │
  │                     │ service-account token ──▶│                       │
  │                     │ add to genet.awsRoles:   │                       │
  │                     │ "arn:…:role/PortalReadOnly,                      │
  │                     │  arn:…:saml-provider/KeycloakPortalIDP" ────────▶│ (user attribute)
  │                     │ UPDATE request → APPROVED ──────────────────────▶│
  │◀── "approved" ──────┤                                                  │
```

### Phase 5: the user signs in to AWS (the portal is not involved)

```
 User                       Keycloak                                  AWS
  │ click "Sign in to the AWS Console"                                  │
  │ GET /realms/aws-portal/protocol/saml/clients/amazon-aws             │
  │────────────────────────▶│ SSO session still valid? (15 min idle / 8 h max)
  │                         │   no → login page again
  │                         │ build assertion:                          │
  │                         │   RoleSessionName = genet                 │
  │                         │   Role = every value in genet.awsRoles    │
  │                         │ sign it with the realm key                │
  │◀── auto-submit form ────┤                                           │
  │ POST SAMLResponse to https://signin.aws.amazon.com/saml ───────────▶│
  │                         │       verify signature against KeycloakPortalIDP cert
  │                         │       1 role  → straight into the console │
  │                         │       2+ roles → "Select a role" picker   │
  │◀──────────── AWS Console as PortalReadOnly/genet (1 h session) ─────┤
```

### Phase 6: the admin revokes

```
 Admin                Portal                    Keycloak                 DB
  │ Revoke #7 ─────────▶│ remove value from genet.awsRoles ──▶│         │
  │                     │ UPDATE request → REVOKED ─────────────────────▶│
  │
  │ effect: the next assertion lacks that role → AWS refuses it.
  │         An AWS session already open keeps working until its 1 h ends.
```

### Side path: promoting an admin

```
 Operator                    Keycloak
   │ grant-portal-admin.sh dana   │
   │─────────────────────────────▶│ add realm role portal-admin to dana
   │                              │ (dana signs in again → token carries it → Admin link)
```

Keycloak is the only party AWS trusts. The portal only edits one Keycloak attribute
(`awsRoles`), and Keycloak turns that attribute into the signed proof that AWS checks.

## Run it

Prerequisites: Docker, Java 21, Maven, the AWS CLI with IAM admin credentials.

```bash
# 1. Keycloak (root compose, unchanged) + the portal's database
docker compose up -d                           # in the project root
docker compose -f access-portal/docker-compose.yml up -d

cd access-portal

# 2. Keycloak realm, clients, mappers, first admin user (portaladmin).
#    The password is one-time: Keycloak makes the admin choose a new one at first sign-in.
PORTAL_ADMIN_PASSWORD='OneTime@1234' ./scripts/setup-portal-realm.sh

# 3. Register the realm in AWS as SAML provider KeycloakPortalIDP
./scripts/setup-aws-provider.sh

# 4. Admin creates any roles to offer (or use the AWS console + aws/trust-policy.json)
./scripts/admin-create-role.sh PortalReadOnly arn:aws:iam::aws:policy/ReadOnlyAccess \
    --description "Read-only access"
./scripts/admin-create-role.sh PortalViewOnly arn:aws:iam::aws:policy/job-function/ViewOnlyAccess \
    --description "View resources and metadata only"

# 5. Start the portal
./run-portal.sh                                # → http://localhost:8081
```

Then:
- Open http://localhost:8081, click **Register**, create a user and request a role.
- In another browser or a private window, sign in as `portaladmin` with the one-time
  password. Choose a new password when Keycloak asks, then approve the request at **Admin**.
- Back as the user, click **Sign in to the AWS Console**.

### End-to-end test

```bash
cd access-portal
python3 -I scripts/e2e-test.py            # --keep leaves the test users in place
```

The script first checks that `portaladmin` is asked for a new password, without
changing it. Then it registers a user and checks the dropdown and the 403 on `/admin`. The
user requests both roles, and it checks that duplicate and untrusted requests are refused.
A second registered user is made admin with `grant-portal-admin.sh` and approves. It
checks that the SAML assertion carries both roles and that STS accepts each one. The
admin revokes one role, and it checks that STS refuses it. Finally it removes the admin
role again with `--revoke`. At the end it deletes its test users and their requests.
It needs the `PortalReadOnly` and `PortalViewOnly` roles from step 4.

### Start over

```bash
# stop ./run-portal.sh first (Ctrl-C)
cd access-portal
./scripts/teardown.sh        # asks first; --yes to skip the question
```

This removes the `aws-portal` realm, the portal database, the `KeycloakPortalIDP`
provider, every IAM role that trusts it, and the generated files. The root demo
(`aws-saml`, `KeycloakIDP`, `Keycloak*` roles) is not touched. Then repeat steps 1–5.

## Files

All paths are under `access-portal/`.

| Path | Purpose |
|---|---|
| `scripts/setup-portal-realm.sh` | Sets up the realm `aws-portal`: registration, `portal-admin` role, OIDC client + service account, AWS SAML client + mappers, admin user. Writes `.env` and `aws/keycloak-portal-idp-metadata.xml`. Safe to re-run. |
| `scripts/setup-aws-provider.sh` | Creates or updates IAM SAML provider `KeycloakPortalIDP` and writes `aws/trust-policy.json`. Creates no roles. |
| `scripts/admin-create-role.sh` | Optional helper: creates a role with the portal trust policy and attaches managed policies. |
| `scripts/grant-portal-admin.sh` | `<username> [--revoke]`: gives an existing user the `portal-admin` role, or removes it. |
| `scripts/teardown.sh` | Removes everything the portal created (see *Start over*). |
| `scripts/e2e-test.py` | End-to-end test of the whole flow against the running stack and AWS. |
| `run-portal.sh` | Loads `.env` and runs the Spring Boot app. |
| `docker-compose.yml` | Postgres for the portal on port 5433. |
| `src/main/java/.../aws/AwsRoleCatalog.java` | Lists IAM roles whose trust policy trusts the portal provider (cached for 60 s). |
| `src/main/java/.../keycloak/KeycloakAdminClient.java` | Edits `awsRoles` with full read-modify-write, so other user attributes are kept. |
| `src/main/java/.../request/AccessRequestService.java` | Request lifecycle: PENDING → APPROVED / REJECTED / CANCELLED, APPROVED → REVOKED. |

## Configuration (env vars)

| Variable | Default |
|---|---|
| `KEYCLOAK_URL` / `KEYCLOAK_REALM` | `http://localhost:8080` / `aws-portal` |
| `PORTAL_CLIENT_SECRET` | from `.env` |
| `PORTAL_DB_URL` / `PORTAL_DB_USER` / `PORTAL_DB_PASSWORD` | `jdbc:postgresql://localhost:5433/portal` / `portal` / `portal_password` |
| `AWS_SAML_PROVIDER_NAME` | `KeycloakPortalIDP` |
| `AWS_ACCOUNT_ID` | looked up with `sts:GetCallerIdentity` |
| `AWS_PROFILE` etc. | standard AWS SDK credential chain. Needs `iam:ListRoles` and `sts:GetCallerIdentity`. |

## Sessions

| Layer | Default | Change with |
|---|---|---|
| Keycloak sign-in (SSO): how long "Sign in to AWS" works without a password | 15 min idle, 8 h max, no "remember me" | `SSO_IDLE_SECONDS`, `SSO_MAX_SECONDS`, then re-run `setup-portal-realm.sh` |
| Portal web session | 15 min idle | `PORTAL_SESSION_TIMEOUT` (e.g. `20m`) |
| AWS console/CLI session after picking a role | 1 h (role `MaxSessionDuration` 3600) | IAM role setting |
| SAML assertion validity (in transit only) | 3 min | SAML client `saml.assertion.lifespan` |
| Approved access | until revoked | Admin page |

Revoking stops new AWS sign-ins at once. An AWS session that's already open lasts until
its 1 h ends.

## Notes

- **Signing key changes:** if the `aws-portal` realm is recreated or its key rotated,
  re-run `setup-portal-realm.sh` and then `setup-aws-provider.sh`. AWS checks the
  assertion signature against the certificate in the metadata it holds.
- **Becoming an admin:** registering never makes someone an admin. The person registers
  normally, then run `./scripts/grant-portal-admin.sh <username>`, or assign `portal-admin`
  in the Keycloak admin console (realm `aws-portal` → Users → Role mapping). Either way,
  they must sign out of the portal and back in.
- **Admin passwords:** any user can change their own password at
  http://localhost:8080/realms/aws-portal/account (Account security → Signing in). The
  Keycloak admin can reset it under Users → Credentials. Email reset is off (no mail server).
  Set `PORTAL_ADMIN_TEMP_PASSWORD=false` for an unattended setup with a permanent first
  password.
- **A role removed in AWS** (or whose trust policy changed) drops out of the dropdown, and
  pending requests for it can no longer be approved.
- Not included yet: email notifications, time-limited access, approval by a second admin.

## Original static demo

This is the first, hard-coded version: one script creates two IAM roles and two users,
and assigns the roles once. It uses realm `aws-saml`, IAM provider `KeycloakIDP` and
roles `KeycloakReadOnly` / `KeycloakAdmin`.

| File | Purpose |
|---|---|
| `docker-compose.yml` | Keycloak 24.0.3 + PostgreSQL 16 (shared with the portal) |
| `setup-keycloak.sh` | Realm `aws-saml`, SAML client, users alice (`Alice@1234!`) and bob (`Bob@1234!`) |
| `setup-aws.sh` | IAM provider `KeycloakIDP`, roles `KeycloakReadOnly` and `KeycloakAdmin`; sets each user's `awsRoles` |
| `verify-saml.sh` | Gets a SAML assertion for a user and exchanges it with STS |
| `keycloak-idp-metadata.xml` | Realm metadata uploaded to AWS |

```bash
docker compose up -d
./setup-keycloak.sh
./setup-aws.sh
./verify-saml.sh alice ADFS_ReadOnly      # bob: ADFS_ReadOnly or ADFS_Admin
```

AWS Console sign-in: http://localhost:8080/realms/aws-saml/protocol/saml/clients/amazon-aws

The full original guide (troubleshooting, HTTPS, teardown) is in the repository history:
`git show 9460a63:README.md`.

The `cassandra-kerberos/` and `kerberos-idp/` folders are separate setups with their own
READMEs.
