"""End-to-end test of the access portal: register -> request -> approve -> SAML -> STS -> revoke.

Needs: Keycloak + portal running, setup scripts done, and roles PortalReadOnly and
PortalViewOnly created with scripts/admin-create-role.sh. Each run registers a new
carolNNNNN user in the aws-portal realm.

    python3 -I scripts/e2e-test.py [portaladmin-password]
"""
import base64, html, http.cookiejar, json, re, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

PORTAL = "http://localhost:8081"
KC_SSO = "http://localhost:8080/realms/aws-portal/protocol/saml/clients/amazon-aws"
ACCOUNT = subprocess.run(["aws", "sts", "get-caller-identity", "--query", "Account", "--output", "text"],
                         capture_output=True, text=True, check=True).stdout.strip()
PROVIDER = f"arn:aws:iam::{ACCOUNT}:saml-provider/KeycloakPortalIDP"
RO = f"arn:aws:iam::{ACCOUNT}:role/PortalReadOnly"
VO = f"arn:aws:iam::{ACCOUNT}:role/PortalViewOnly"
USER = f"carol{int(time.time()) % 100000}"
PASSWORD = "Carol@1234!"
ADMIN_PASSWORD = sys.argv[1] if len(sys.argv) > 1 else "Admin@1234!"


def ok(msg): print(f"  [PASS] {msg}")
def fail(msg): print(f"  [FAIL] {msg}"); sys.exit(1)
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


def login(b, username, password):
    url, page = b.get(PORTAL + "/")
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


print(f"\n== 1. Self-registration as {USER}")
user = Browser()
url, page = user.get(PORTAL + "/")
check("/realms/aws-portal/" in url, "portal redirects to Keycloak login")
reg = re.search(r'href="([^"]*login-actions/registration[^"]*)"', page)
check(reg is not None, "login page offers a Register link")
_, page = user.get(urllib.parse.urljoin(url, html.unescape(reg.group(1))))
_, url, page = user.post(form_action(page, "registration"), {
    "username": USER, "email": f"{USER}@example.com", "firstName": "Carol", "lastName": "Test",
    "password": PASSWORD, "password-confirm": PASSWORD})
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

print("\n== 4. Admin approves")
admin = Browser()
url, page = login(admin, "portaladmin", ADMIN_PASSWORD)
check(">Admin<" in page, "portaladmin sees the Admin link")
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
check(roles == sorted([f"{RO},{PROVIDER}", f"{VO},{PROVIDER}"]), f"assertion carries 2 Role values (AWS shows picker)")
check(session == USER, f"RoleSessionName = {session}")
check(re.search(r'\sName="Role"', xml) is None, "no stray basic-format Role attribute")
check(xml.count("<dsig:Signature") + xml.count("<ds:Signature") >= 1, "response/assertion signed")
for arn in (RO, VO):
    code, out = sts(b64, arn)
    check(code == 0, f"STS AssumeRoleWithSAML -> {out}")

print("\n== 6. Admin revokes PortalViewOnly")
_, page = admin.get(PORTAL + "/admin")
row = re.search(r'<td>(\d+)</td>\s*<td>' + USER + r'</td>\s*<td>PortalViewOnly</td>', page)
_, _, page = admin.post(f"{PORTAL}/admin/requests/{row.group(1)}/revoke", {"_csrf": csrf(page), "note": "e2e revoke"})
check(flash(page)[0] == "ok", flash(page)[1])
b64, roles, _, _ = saml_roles(user)
check(roles == [f"{RO},{PROVIDER}"], "next assertion carries only PortalReadOnly")
code, out = sts(b64, VO)
check(code != 0, "STS refuses the revoked role")
code, out = sts(b64, RO)
check(code == 0, f"STS still allows PortalReadOnly -> {out}")

print(f"\nALL CHECKS PASSED (test user: {USER})")
