# AWS Access Portal (self-service, admin-approved)

This is a dynamic version of the Keycloak → AWS SAML demo in the project root. Here the
admin only creates IAM roles in AWS. Users sign up, request roles, and once the admin
approves, they sign in to AWS and pick from every role they hold.

The root demo (realm `aws-saml`, provider `KeycloakIDP`, users alice and bob) is
untouched. This setup uses its own realm and its own IAM SAML provider next to it.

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

## Run it

Prerequisites: Docker, Java 21, Maven, the AWS CLI with IAM admin credentials.

```bash
# 1. Keycloak (root compose, unchanged) + the portal's database
docker compose up -d                           # in the project root
docker compose -f access-portal/docker-compose.yml up -d

cd access-portal

# 2. Keycloak realm, clients, mappers, first admin user
PORTAL_ADMIN_PASSWORD='choose-one' ./scripts/setup-portal-realm.sh

# 3. Register the realm in AWS as SAML provider KeycloakPortalIDP
./scripts/setup-aws-provider.sh

# 4. Admin creates any roles to offer (or use the AWS console + aws/trust-policy.json)
./scripts/admin-create-role.sh PortalReadOnly arn:aws:iam::aws:policy/ReadOnlyAccess \
    --description "Read-only access"
./scripts/admin-create-role.sh PortalAdmin arn:aws:iam::aws:policy/AdministratorAccess \
    --description "Full admin"

# 5. Start the portal
./run-portal.sh                                # → http://localhost:8081
```

Then:
- Open http://localhost:8081, click **Register**, create a user and request a role.
- In another browser or a private window, sign in as `portaladmin` and approve it at
  **Admin**.
- Back as the user, click **Sign in to the AWS Console**.

### End-to-end test

```bash
python3 -I scripts/e2e-test.py            # optional arg: portaladmin password
```

The script registers a new user and checks the dropdown and the 403 on `/admin`. It
requests both roles, then checks that duplicate and untrusted requests are refused. The
admin approves, and it checks that the SAML assertion carries both roles and that STS
accepts each one. Finally the admin revokes one role, and it checks that STS refuses
that role. It needs the `PortalReadOnly` and `PortalViewOnly` roles from step 4
(`PortalViewOnly` uses `arn:aws:iam::aws:policy/job-function/ViewOnlyAccess`). Each run
leaves a new `carolNNNNN` user in the realm.

## Files

| Path | Purpose |
|---|---|
| `scripts/setup-portal-realm.sh` | Sets up the realm `aws-portal`: registration, `portal-admin` role, OIDC client + service account, AWS SAML client + mappers, admin user. Writes `.env` and `aws/keycloak-portal-idp-metadata.xml`. Safe to re-run. |
| `scripts/setup-aws-provider.sh` | Creates or updates IAM SAML provider `KeycloakPortalIDP` and writes `aws/trust-policy.json`. Creates no roles. |
| `scripts/admin-create-role.sh` | Optional helper: creates a role with the portal trust policy and attaches managed policies. |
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

## Notes

- **Signing key changes:** if the `aws-portal` realm is recreated or its key rotated,
  re-run `setup-portal-realm.sh` and then `setup-aws-provider.sh`. AWS checks the
  assertion signature against the certificate in the metadata it holds.
- **Becoming an admin:** grant the realm role `portal-admin` in the Keycloak admin console
  (realm `aws-portal` → Users → Role mapping). The user has to sign in to the portal again.
- **A role removed in AWS** (or whose trust policy changed) drops out of the dropdown, and
  pending requests for it can no longer be approved.
- Not included yet: email notifications, time-limited access, approval by a second admin.
