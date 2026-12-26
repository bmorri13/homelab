"""Log in to Authentik as a person would, and use the login for Splunk and Cribl
(../test-upgrade.sh).

    check_login.py <authentik url> <state file>

USERNAME and PASSWORD come from the environment. The first run enrols an authenticator app
and writes its secret to the state file; later runs log in with that same app, so they
only pass when the user, the password and the second factor survived.
Standard library only.
"""
import base64
import hashlib
import hmac
import html.parser
import http.cookiejar
import json
import os
import pathlib
import re
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zlib

BASE, STATE = sys.argv[1], pathlib.Path(sys.argv[2])
USER, PASSWORD = os.environ["USERNAME"], os.environ["PASSWORD"]
HOST = {"Host": "auth.bmosan.com", "X-Forwarded-Proto": "https", "X-Forwarded-Host": "auth.bmosan.com"}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Browser:
    def __init__(self):
        # the cookies are for https, and this talks to the pod over a port-forward
        policy = http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https"))
        self.jar = http.cookiejar.CookieJar(policy)
        self.open = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar), NoRedirect).open

    def request(self, path, data=None, headers=None):
        """(status, where it redirects to, body)"""
        csrf = next((c.value for c in self.jar if c.name == "authentik_csrf"), None)
        req = urllib.request.Request(BASE + path, data=None if data is None else json.dumps(data).encode(), headers={
            **HOST, "Accept": "application/json", **({} if data is None else {"Content-Type": "application/json"}),
            **({"X-authentik-CSRF": csrf, "Referer": "https://auth.bmosan.com/"} if csrf else {}), **(headers or {})})
        try:
            with self.open(req, timeout=60) as r:
                return r.status, None, r.read().decode()
        except urllib.error.HTTPError as e:
            if e.code in (301, 302, 303, 307):
                return e.code, e.headers["Location"], ""
            raise SystemExit(f"FAIL {path.split('?')[0]} answered {e.code}: {e.read()[:300]!r}") from e

    def flow(self, slug, query="", answer=None):
        """The flow's next question, after giving this answer to the current one."""
        path = f"/api/v3/flows/executor/{slug}/?query={urllib.parse.quote(query)}"
        status, _, body = self.request(path, answer)
        if status != 200:  # an accepted answer sends the browser back for the next question
            status, _, body = self.request(path)
        step = json.loads(body)
        errors = step.get("response_errors")
        if errors:
            raise SystemExit(f"FAIL {step['component']} refused the answer: {json.dumps(errors)[:300]}")
        return step


class Form(html.parser.HTMLParser):
    """The one form on a page: where it goes, and its hidden fields."""

    def __init__(self, page):
        super().__init__()
        self.url, self.fields = None, {}
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "form":
            self.url = attrs.get("action")
        elif tag == "input":
            self.fields[attrs.get("name")] = attrs.get("value")


def ok(text):
    print("ok   " + text, flush=True)


def need(condition, text, got=""):
    if not condition:
        raise SystemExit(f"FAIL {text}: {str(got)[:400]}")
    ok(text)


def code(secret):
    """A code from the authenticator app. Authentik takes each one once."""
    used = STATE.with_suffix(".used")
    while used.exists() and int(used.read_text()) >= int(time.time()) // 30:
        time.sleep(1)
    window = int(time.time()) // 30
    used.write_text(str(window))
    digest = hmac.new(base64.b32decode(secret + "=" * (-len(secret) % 8)), struct.pack(">Q", window), hashlib.sha1).digest()
    at = digest[-1] & 15
    return f"{(struct.unpack('>I', digest[at:at + 4])[0] & 0x7FFFFFFF) % 1_000_000:06d}"


def login():
    b, slug = Browser(), "default-authentication-flow"
    step = b.flow(slug)
    need(step["component"] == "ak-stage-identification", "the login page asks who you are", step)
    step = b.flow(slug, answer={"component": step["component"], "uid_field": USER})
    need(step["component"] == "ak-stage-password", "then for the password", step)
    step = b.flow(slug, answer={"component": step["component"], "password": PASSWORD})
    need(step["component"] == "ak-stage-authenticator-validate", "a right password alone is not enough: it asks for a second factor", step)
    if STATE.exists():
        need(any(d["device_class"] == "totp" for d in step["device_challenges"]), "it knows the authenticator app", step["device_challenges"])
        step = b.flow(slug, answer={"component": step["component"], "code": code(json.loads(STATE.read_text())["totp"])})
    else:
        stages = {s["meta_model_name"].split(".")[-1]: s["pk"] for s in step["configuration_stages"]}
        need(set(stages) == {"authenticatortotpstage", "authenticatorwebauthnstage"}, "a new user has to set one up: an app or a passkey", stages)
        step = b.flow(slug, answer={"component": step["component"], "selected_stage": stages["authenticatortotpstage"]})
        need(step["component"] == "ak-stage-authenticator-totp", "it offers the authenticator app", step.get("component"))
        secret = urllib.parse.parse_qs(urllib.parse.urlsplit(step["config_url"]).query)["secret"][0]
        step = b.flow(slug, answer={"component": step["component"], "code": code(secret)})
        if step["component"] == "ak-stage-authenticator-validate":
            step = b.flow(slug, answer={"component": step["component"], "code": code(secret)})
        STATE.write_text(json.dumps({"totp": secret}))
    need(step["component"] == "xak-flow-redirect", "the login completes", step.get("component"))
    me = json.loads(b.request("/api/v3/core/users/me/")[2])["user"]
    need(me["username"] == USER, "and Authentik knows who it is", me["username"])
    return b


def splunk(b):
    """What a browser does when Splunk Web sends it to log in (00_homelab_auth): the same
    address, issuer and return address. Returns the signing certificate."""
    asks = ('<samlp:AuthnRequest xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" '
            f'ID="ci{int(time.time())}" Version="2.0" IssueInstant="{time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}" '
            'AssertionConsumerServiceURL="https://splunk.bmosan.com/saml/acs" ProtocolBinding="urn:oasis:names:tc:SAML:2.0:bindings:HTTP-POST">'
            '<saml:Issuer>https://splunk.bmosan.com</saml:Issuer>'
            '<samlp:NameIDPolicy Format="urn:oasis:names:tc:SAML:1.1:nameid-format:unspecified" AllowCreate="true"/></samlp:AuthnRequest>')
    packed = zlib.compressobj(wbits=-15)
    packed = base64.b64encode(packed.compress(asks.encode()) + packed.flush()).decode()
    to = "/application/saml/splunk/sso/binding/redirect/?" + urllib.parse.urlencode({"SAMLRequest": packed, "RelayState": "ci"})
    slug = "default-provider-authorization-implicit-consent"
    # With nothing left to ask, Authentik answers with the form itself. It can also go
    # through its flow page, which gets the same form as data.
    for _ in range(5):
        status, where, body = b.request(to)
        where = where or ""
        if status == 200 or f"/if/flow/{slug}/" in where:
            break
        need(where, "Splunk's login address leads on", (status, body[:200]))
        at = urllib.parse.urlsplit(where)
        to = at.path + ("?" + at.query if at.query else "")
    if status == 200:
        form = Form(body)
        url, fields = form.url, form.fields
    else:
        step = b.flow(slug, urllib.parse.urlsplit(where).query)
        url, fields = step.get("url"), step.get("attrs") or {}
    need(url == "https://splunk.bmosan.com/saml/acs" and "SAMLResponse" in fields, "it sends the browser back to Splunk with an answer", (to[:80], url, sorted(map(str, fields))))
    need(fields.get("RelayState") == "ci", "with Splunk's own state", sorted(fields))
    ns = {"p": "urn:oasis:names:tc:SAML:2.0:protocol", "a": "urn:oasis:names:tc:SAML:2.0:assertion", "d": "http://www.w3.org/2000/09/xmldsig#"}
    root = ET.fromstring(base64.b64decode(fields["SAMLResponse"]))
    claim = root.find("a:Assertion", ns)
    need(root.find("p:Status/p:StatusCode", ns).get("Value").endswith(":Success") and claim is not None, "the answer is a success")
    need(claim.findtext("a:Subject/a:NameID", namespaces=ns) == USER, "for the right user")
    need(root.findtext("a:Issuer", namespaces=ns) == "https://auth.bmosan.com/application/saml/splunk/metadata/", "from the issuer Splunk expects", root.findtext("a:Issuer", namespaces=ns))
    need(claim.findtext("a:Conditions/a:AudienceRestriction/a:Audience", namespaces=ns) == "https://splunk.bmosan.com", "meant for Splunk")
    has = {a.get("Name"): [v.text for v in a.findall("a:AttributeValue", ns)] for a in claim.findall("a:AttributeStatement/a:Attribute", ns)}
    need(has.get("role") == ["splunk-admin"] and has.get("mail") and has.get("realName"), "with the role, mail and name Splunk reads", has)
    signed = [s for s in (root.find("d:Signature", ns), claim.find("d:Signature", ns)) if s is not None]
    how = {s.find("d:SignedInfo/d:SignatureMethod", ns).get("Algorithm") for s in signed}
    need(len(signed) == 2 and all(re.search(r"rsa-sha(256|384|512)$", x) for x in how), "both the response and the assertion are signed in a way Splunk accepts", how)
    certs = {"".join(s.findtext("d:KeyInfo/d:X509Data/d:X509Certificate", namespaces=ns).split()) for s in signed}
    need(len(certs) == 1, "with one certificate")
    return hashlib.sha256(base64.b64decode(certs.pop())).hexdigest()


def gates(b):
    """Forward auth, as Traefik asks it for each request to these hosts."""
    for host in ("cribl.bmosan.com", "phoenix.bmosan.com"):
        for _ in range(60):  # the embedded outpost picks up its providers a little after the start
            try:
                status, where, _ = b.request("/outpost.goauthentik.io/auth/traefik", headers={
                    "Host": "10.43.200.11", "X-Forwarded-Host": host, "X-Forwarded-Proto": "https", "X-Forwarded-Uri": "/", "X-Forwarded-Method": "GET"})
            except SystemExit as e:
                status, where = 0, str(e)
            if status == 302:
                break
            time.sleep(3)
        need(status == 302 and "/application/o/authorize/" in where, f"{host} is closed without a login, and sends you to one", (status, where))
    status, _, body = b.request("/application/o/cribl/.well-known/openid-configuration")
    need(status == 200 and "authorization_endpoint" in body, "the address the after-merge probe reads answers", status)


session = login()
fingerprint = splunk(session)
gates(Browser())
state = json.loads(STATE.read_text())
need(state.setdefault("signing", fingerprint) == fingerprint, "Splunk's signing certificate is the same as before", fingerprint)
STATE.write_text(json.dumps(state))
