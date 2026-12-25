"""End-to-end test of the access portal against the running stack and AWS.

Flow: a user self-registers -> requests roles -> a second self-registered user is
promoted with grant-portal-admin.sh -> approves -> the user's SAML assertion carries
both roles -> STS accepts them -> the admin revokes one -> STS refuses it.
Also checks that portaladmin is forced to choose a new password at first sign-in
(without completing that step, so the real admin password is left to a human).

Needs: Keycloak + portal running, setup scripts done, and roles PortalReadOnly and
PortalViewOnly created with scripts/admin-create-role.sh. The test users it creates
are deleted at the end (pass --keep to leave them).

    python3 -I scripts/e2e-test.py [--keep]
"""
import base64, html, http.cookiejar, json, os, re, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
PORTAL = "http://localhost:8081"
KC = os.environ.get("KC_URL", "http://localhost:8080")
REALM = "aws-portal"
KC_SSO = f"{KC}/realms/{REALM}/protocol/saml/clients/amazon-aws"
ACCOUNT = subprocess.run(["aws", "sts", "get-caller-identity", "--query", "Account", "--output", "text"],
                         capture_output=True, text=True, check=True).stdout.strip()
PROVIDER = f"arn:aws:iam::{ACCOUNT}:saml-provider/KeycloakPortalIDP"
RO = f"arn:aws:iam::{ACCOUNT}:role/PortalReadOnly"
VO = f"arn:aws:iam::{ACCOUNT}:role/PortalViewOnly"
STAMP = int(time.time()) % 100000
USER, APPROVER = f"e2e-user{STAMP}", f"e2e-approver{STAMP}"
PASSWORD = "E2e@Test1234!"
KEEP = "--keep" in sys.argv


def ok(msg): print(f"  [PASS] {msg}")
def fail(msg): print(f"  [FAIL] {msg}"); cleanup(); sys.exit(1)
def check(cond, msg): ok(msg) if cond else fail(msg)


class Browser:
    def __init__(self):
        self.jar = http.cookiejar.CookieJar()
        self.op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))

    def get(self, url):
        r = self.op.open(url)
        return r.geturl(), r.read().decode()

    def post(self, url, data):
        try:
            r = self.op.open(urllib.request.Request(url, urllib.parse.urlencode(data).encode()))
            return r.status, r.geturl(), r.read().decode()
        except urllib.error.HTTPError as e:
            return e.code, url, e.read().decode()

    def status(self, url):
        try:
            return self.op.open(url).status
        except urllib.error.HTTPError as e:
            return e.code


def form_action(page, marker=None):
    for m in re.finditer(r'<form[^>]*action="([^"]+)"', page):
        if marker is None or marker in m.group(1):
            return html.unescape(m.group(1))
    raise RuntimeError("form not found:\n" + page[:1500])


def csrf(page):
    return re.search(r'name="_csrf" value="([^"]+)"', page).group(1)


def flash(page):
    m = re.search(r'class="flash (ok|err)">([^<]*)<', page)
    return (m.group(1), html.unescape(m.group(2))) if m else (None, None)


def register(b, username):
    url, page = b.get(PORTAL + "/")
    reg = re.search(r'href="([^"]*login-actions/registration[^"]*)"', page)
    if not reg:
        fail("login page has no Register link")
    _, page = b.get(urllib.parse.urljoin(url, html.unescape(reg.group(1))))
    _, url, page = b.post(form_action(page, "registration"), {
        "username": username, "email": f"{username}@example.com", "firstName": "E2E", "lastName": "Test",
        "password": PASSWORD, "password-confirm": PASSWORD})
    return url, page


def login(b, username, password):
    _, page = b.get(PORTAL + "/")
    _, url, page = b.post(form_action(page, "login-actions/authenticate"),
                          {"username": username, "password": password})
    return url, page


def saml_roles(b):
    _, page = b.get(KC_SSO)
    m = re.search(r'name="SAMLResponse"\s+value="([^"]+)"', page)
    if not m:
        fail("no SAMLResponse in Keycloak reply:\n" + page[:800])
    b64 = re.sub(r"\s", "", m.group(1))
    xml = base64.b64decode(b64).decode()
    role_attr = re.search(r'Name="https://aws.amazon.com/SAML/Attributes/Role".*?</saml:Attribute>', xml, re.S)
    roles = re.findall(r"<saml:AttributeValue[^>]*>([^<]+)<", role_attr.group(0)) if role_attr else []
    session = re.search(r'RoleSessionName".*?<saml:AttributeValue[^>]*>([^<]+)<', xml, re.S)
    return b64, sorted(roles), session.group(1) if session else None, xml


def sts(b64, role_arn):
    p = subprocess.run(["aws", "sts", "assume-role-with-saml", "--role-arn", role_arn,
                        "--principal-arn", PROVIDER, "--saml-assertion", b64,
                        "--duration-seconds", "900", "--output", "json"], capture_output=True, text=True)
    return p.returncode, (json.loads(p.stdout)["AssumedRoleUser"]["Arn"] if p.returncode == 0 else p.stderr.strip())


def kc_admin_token():
    data = urllib.parse.urlencode({"username": os.environ.get("KC_ADMIN", "admin"),
                                   "password": os.environ.get("KC_PASS", "admin_password"),
                                   "grant_type": "password", "client_id": "admin-cli"}).encode()
    return json.load(urllib.request.urlopen(f"{KC}/realms/master/protocol/openid-connect/token", data))["access_token"]


def cleanup():
    if KEEP:
        print(f"\n(--keep) left test users {USER}, {APPROVER}")
        return
    print("\n== Cleanup")
    try:
        token = kc_admin_token()
        for name in (USER, APPROVER):
            req = urllib.request.Request(f"{KC}/admin/realms/{REALM}/users?username={name}&exact=true",
                                         headers={"Authorization": f"Bearer {token}"})
            for u in json.load(urllib.request.urlopen(req)):
                urllib.request.urlopen(urllib.request.Request(f"{KC}/admin/realms/{REALM}/users/{u['id']}",
                                       method="DELETE", headers={"Authorization": f"Bearer {token}"}))
        subprocess.run(["docker", "exec", "access-portal-db", "psql", "-U", "portal", "-d", "portal", "-qc",
                        f"delete from access_request where username in ('{USER}','{APPROVER}')"],
                       check=True, capture_output=True)
        print(f"  deleted Keycloak users and portal requests of {USER}, {APPROVER}")
    except Exception as e:
        print(f"  cleanup incomplete: {e}")


print("\n== 0. portaladmin must set a new password at first sign-in")
first = Browser()
_, page = login(first, "portaladmin", os.environ.get("PORTAL_ADMIN_PASSWORD", "Admin@1234!"))
if "UPDATE_PASSWORD" in page or "password-new" in page:
    ok("portaladmin is asked to choose a new password (left unchanged)")
elif "My access" in page:
    ok("portaladmin signs in with a permanent password")
else:
    print("  [SKIP] portaladmin's password was already changed (set PORTAL_ADMIN_PASSWORD to check it)")

print(f"\n== 1. Self-registration as {USER}")
user = Browser()
url, page = user.get(PORTAL + "/")
check(f"/realms/{REALM}/" in url, "portal redirects to Keycloak login")
url, page = register(user, USER)
check(url.startswith(PORTAL) and "Request access" in page, "registered and landed on portal home")
check("Sign in to the AWS Console" not in page, "no AWS button before any approval")
options = re.findall(r'<option value="(arn:[^"]+)"', page)
check(RO in options and VO in options, f"dropdown lists AWS roles: {[o.split('/')[-1] for o in options]}")

print("\n== 2. Non-admin cannot reach /admin")
check(user.status(PORTAL + "/admin") == 403, "/admin returns 403 for a regular user")

print("\n== 3. Request both roles")
for arn in (RO, VO):
    _, _, page = user.post(PORTAL + "/requests", {"_csrf": csrf(page), "roleArn": arn, "justification": "e2e test"})
    kind, msg = flash(page)
    check(kind == "ok", f"request submitted: {msg}")
_, _, page = user.post(PORTAL + "/requests", {"_csrf": csrf(page), "roleArn": RO, "justification": "dup"})
check(flash(page)[0] == "err", f"duplicate request refused: {flash(page)[1]}")
_, _, page = user.post(PORTAL + "/requests", {"_csrf": csrf(page),
                       "roleArn": f"arn:aws:iam::{ACCOUNT}:role/KeycloakAdmin", "justification": "sneaky"})
check(flash(page)[0] == "err", f"role not trusting portal provider refused: {flash(page)[1]}")

print(f"\n== 4. {APPROVER} self-registers, is promoted with grant-portal-admin.sh, approves")
admin = Browser()
register(admin, APPROVER)
check(admin.status(PORTAL + "/admin") == 403, "freshly registered user is NOT an admin")
p = subprocess.run([os.path.join(HERE, "grant-portal-admin.sh"), APPROVER], capture_output=True, text=True)
check(p.returncode == 0, p.stdout.strip().splitlines()[0] if p.returncode == 0 else p.stderr.strip())
admin = Browser()                       # sign in again so the new role is in the token
_, page = login(admin, APPROVER, PASSWORD)
check(">Admin<" in page, f"{APPROVER} sees the Admin link after signing in again")
_, page = admin.get(PORTAL + "/admin")
ids = [int(i) for i, u in re.findall(r'<td>(\d+)</td>\s*<td><strong>([^<]+)</strong>', page) if u == USER]
check(len(ids) == 2, f"admin sees {USER}'s 2 pending requests: {ids}")
for rid in ids:
    _, _, page = admin.post(f"{PORTAL}/admin/requests/{rid}/approve", {"_csrf": csrf(page), "note": "ok"})
    check(flash(page)[0] == "ok", flash(page)[1])

print("\n== 5. User signs in to AWS (SAML) — both roles in assertion")
_, page = user.get(PORTAL + "/")
check("Sign in to the AWS Console" in page, "AWS button now shown")
b64, roles, session, xml = saml_roles(user)
check(roles == sorted([f"{RO},{PROVIDER}", f"{VO},{PROVIDER}"]), "assertion carries 2 Role values (AWS shows picker)")
check(session == USER, f"RoleSessionName = {session}")
check(re.search(r'\sName="Role"', xml) is None, "no stray basic-format Role attribute")
check(xml.count("<dsig:Signature") + xml.count("<ds:Signature") >= 1, "response/assertion signed")
for arn in (RO, VO):
    code, out = sts(b64, arn)
    check(code == 0, f"STS AssumeRoleWithSAML -> {out}")

print("\n== 6. Admin revokes PortalViewOnly")
_, page = admin.get(PORTAL + "/admin")
row = re.search(r'<td>(\d+)</td>\s*<td>' + re.escape(USER) + r'</td>\s*<td>PortalViewOnly</td>', page)
_, _, page = admin.post(f"{PORTAL}/admin/requests/{row.group(1)}/revoke", {"_csrf": csrf(page), "note": "e2e revoke"})
check(flash(page)[0] == "ok", flash(page)[1])
b64, roles, _, _ = saml_roles(user)
check(roles == [f"{RO},{PROVIDER}"], "next assertion carries only PortalReadOnly")
code, out = sts(b64, VO)
check(code != 0, "STS refuses the revoked role")
code, out = sts(b64, RO)
check(code == 0, f"STS still allows PortalReadOnly -> {out}")

print("\n== 7. grant-portal-admin.sh --revoke")
p = subprocess.run([os.path.join(HERE, "grant-portal-admin.sh"), APPROVER, "--revoke"], capture_output=True, text=True)
check(p.returncode == 0, p.stdout.strip().splitlines()[0] if p.returncode == 0 else p.stderr.strip())
admin = Browser()
login(admin, APPROVER, PASSWORD)
check(admin.status(PORTAL + "/admin") == 403, f"{APPROVER} lost admin access after signing in again")

print("\nALL CHECKS PASSED")
cleanup()
