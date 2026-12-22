"""Disposable SimpleSAMLphp IdP and Keycloak broker for the OSS sign-in rehearsal."""

import base64
import json
import secrets
import ssl
import subprocess
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen
from xml.etree import ElementTree

# Image indexes fix the actual software while allowing both amd64 and arm64.
IDP = "cirrusid/simplesamlphp@sha256:1b7da7ac2d1ce240522532ed4bd77a8552cd2bb429ecc6118e8b807c4eb43f04"
BROKER = "quay.io/keycloak/keycloak@sha256:c68e286cacd87b942ac1939a0a1481461109d6acd3a57dc496969a319a76bbf0"
POSTGRES = "postgres@sha256:cac45fb483caee3668946088a1c0532db89d5285c28dbfeac889b4068296e06f"
PERSISTENT = "urn:oasis:names:tc:SAML:2.0:nameid-format:persistent"
POST = "urn:oasis:names:tc:SAML:2.0:bindings:HTTP-POST"
MD = "{urn:oasis:names:tc:SAML:2.0:metadata}"
DS = "{http://www.w3.org/2000/09/xmldsig#}"
SSP = "/var/simplesamlphp"


def request(method, uri, data=None, token=None):
    headers = {"Content-Type": "application/json"}
    if isinstance(data, bytes):
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif data is not None:
        data = json.dumps(data).encode()
    if token:
        headers["Authorization"] = "Bearer " + token
    with urlopen(Request(uri, data=data, headers=headers, method=method), timeout=8) as response:
        body = response.read()
        return json.loads(body) if body and "json" in response.headers.get_content_type() else body


def wait_for(uri):
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        try:
            return request("GET", uri)
        except (HTTPError, URLError, TimeoutError, ConnectionError):
            time.sleep(0.5)
    raise RuntimeError("A disposable provider did not become ready")


class Containers:
    def __init__(self, directory, context):
        self.directory = directory
        self.docker = ["docker", "--context", context]
        self.ids = []
        self.network = None

    def run(self, *args, stdin=None):
        return subprocess.run(self.docker + list(args), input=stdin, capture_output=True,
                              check=True, timeout=180).stdout.decode().strip()

    def create_network(self):
        self.network = self.run("network", "create", "--label", "org.ixway.qualification=saml",
                                "ixway-saml-" + secrets.token_hex(10))

    def start(self, image, port, variables, *args, memory="512m"):
        # Copy secrets through a private env-file, never Docker command arguments.
        env = self.directory / ("container-" + str(len(self.ids)) + ".env")
        env.write_text("".join(f"{key}={value}\n" for key, value in variables.items()))
        ident = self.run("create", "--label", "org.ixway.qualification=saml",
                         "--log-driver", "none", "--network", self.network, "--memory", memory, "--env-file", str(env),
                         "-p", f"127.0.0.1::{port}", image, *args)
        self.ids.append(ident)
        self.run("start", ident)
        host = self.run("port", ident, f"{port}/tcp")
        if not host.startswith("127.0.0.1:"):
            raise RuntimeError("Expected a loopback-only published port")
        return ident, int(host.rsplit(":", 1)[1])

    def copy(self, ident, path, destination):
        self.run("cp", str(path), ident + ":" + destination)

    def cleanup(self):
        failed = []
        for ident in reversed(self.ids):
            try:
                self.run("rm", "-fv", ident)
            except (subprocess.SubprocessError, OSError):
                failed.append(ident)
        if failed:
            raise RuntimeError("Remove these owned containers with docker rm -fv: " + " ".join(failed))
        if self.network:
            try:
                self.run("network", "rm", self.network)
            except (subprocess.SubprocessError, OSError):
                raise RuntimeError("Remove this owned network with docker network rm: " + self.network) from None


class Providers:
    def __init__(self, containers, settings):
        self.c = containers
        self.settings = settings
        self.dir = containers.directory
        self.admin_password = secrets.token_urlsafe(32)
        self.token_deadline = 0

    def file(self, name, contents):
        path = self.dir / name
        path.write_text(contents)
        return path

    def certificate(self, name):
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                        "-subj", "/CN=Disposable-Ixway-" + name, "-keyout", str(self.dir / (name + ".pem")),
                        "-out", str(self.dir / (name + ".crt"))], check=True, capture_output=True)

    def start(self):
        self.idp, port = self.c.start(IDP, 80, {"SSP_ADMIN_PASSWORD": secrets.token_hex(24),
                                                "SSP_SECRET_SALT": secrets.token_hex(32)})
        self.settings["idp"] = f"http://127.0.0.1:{port}"
        self.kc, port = self.c.start(BROKER, 8080, {"KC_BOOTSTRAP_ADMIN_USERNAME": "setup",
                    "KC_BOOTSTRAP_ADMIN_PASSWORD": self.admin_password}, "start-dev",
                    "--hostname-strict=false", memory="768m")
        self.base = f"http://127.0.0.1:{port}"
        self.realm = self.settings["issuer"] = self.base + "/realms/rehearsal"
        self.prepare_idp()
        wait_for(self.base + "/realms/master/.well-known/openid-configuration")
        request("POST", self.base + "/admin/realms", {"realm": "rehearsal", "enabled": True,
                "sslRequired": "none", "registrationAllowed": False}, self.admin_token())
        self.configure_broker()

    def prepare_idp(self):
        for name in ("original", "replacement"):
            self.certificate(name)
            for ext in (".pem", ".crt"):
                path = self.dir / (name + ext)
                self.c.copy(self.idp, path, SSP + "/cert/" + path.name)
            self.c.run("exec", self.idp, "chown", "www-data:www-data", SSP + "/cert/" + name + ".pem")
            self.c.run("exec", self.idp, "chmod", "644", SSP + "/cert/" + name + ".crt")
        config = self.file("config-override.php", """<?php
$config['enable.saml20-idp'] = true;
$config['module.enable']['exampleauth'] = true;
$config['session.cookie.secure'] = false;
$config['session.cookie.samesite'] = 'Lax';
$config['baseurlpath'] = '%s/simplesaml/';
""" % self.settings["idp"])
        auth = self.file("authsources.php", """<?php
$config = ['company' => ['exampleauth:UserPass',
 'operator:%s' => ['uid'=>['stable-employee'], 'mail'=>['idp@example.invalid']],
 'colleague:%s' => ['uid'=>['stable-member'], 'mail'=>['employee@example.invalid']]]];
""" % (self.settings["idp_password"], self.settings["colleague_password"]))
        for path in (config, auth):
            self.php(path, "config")
        # This container normally exposes SSP via its HTTPS virtual host. HTTP is
        # confined to loopback so the non-production Ixway runtime can use it.
        apache = self.file("rehearsal.conf", """Alias /simplesaml/ /var/simplesamlphp/public/
<Directory /var/simplesamlphp/public/>
Require all granted
AllowOverride All
</Directory>
""")
        self.c.copy(self.idp, apache, "/etc/apache2/conf-enabled/rehearsal.conf")
        self.metadata = self.settings["idp"] + "/simplesaml/saml2/idp/metadata.php"
        self.sign_with("original")

    def php(self, path, section):
        destination = SSP + "/" + section + "/" + path.name
        self.c.copy(self.idp, path, destination)
        self.c.run("exec", self.idp, "chown", "www-data:www-data", destination)

    def sign_with(self, name):
        self.php(self.file("saml20-idp-hosted.php", """<?php
$metadata['urn:ixway:rehearsal:company'] = [
 'host'=>'__DEFAULT__', 'auth'=>'company', 'privatekey'=>'%s.pem', 'certificate'=>'%s.crt',
 'saml20.sign.response'=>true, 'saml20.sign.assertion'=>true, 'validate.authnrequest'=>true,
 'NameIDFormat'=>['%s'], 'authproc'=>[50=>['class'=>'saml:AttributeNameID',
 'Format'=>'%s', 'identifyingAttribute'=>'uid']]];
""" % (name, name, PERSISTENT, PERSISTENT)), "metadata")
        # Reset PHP opcode caches so the very next browser login uses this key.
        self.c.run("exec", self.idp, "apache2ctl", "graceful")

        expected = ssl.PEM_cert_to_DER_cert((self.dir / (name + ".crt")).read_text())
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            metadata = ElementTree.fromstring(wait_for(self.metadata))
            actual = metadata.find(".//" + DS + "X509Certificate").text
            if base64.b64decode(actual) == expected:
                return
            time.sleep(0.2)
        raise RuntimeError("Published IdP metadata did not adopt the selected signing certificate")

    def admin_token(self):
        if time.monotonic() >= self.token_deadline:
            credentials = urlencode({"client_id": "admin-cli", "grant_type": "password",
                                     "username": "setup", "password": self.admin_password}).encode()
            response = request("POST", self.base + "/realms/master/protocol/openid-connect/token", credentials)
            self.token = response["access_token"]
            self.token_deadline = time.monotonic() + max(1, response["expires_in"] - 10)
        return self.token

    def admin(self, method, path, data=None):
        return request(method, self.base + "/admin/realms/rehearsal" + path, data, self.admin_token())

    def flow(self, alias, provider, config=None):
        self.admin("POST", "/authentication/flows", {"alias": alias, "providerId": "basic-flow",
                                                         "topLevel": True, "builtIn": False})
        path = "/authentication/flows/" + alias + "/executions"
        self.admin("POST", path + "/execution", {"provider": provider})
        execution = self.admin("GET", path)[0]
        if config:
            self.admin("POST", "/authentication/executions/" + execution["id"] + "/config",
                       {"alias": alias + "-settings", "config": config})
        execution["requirement"] = "REQUIRED"
        self.admin("PUT", path, execution)
        return next(f["id"] for f in self.admin("GET", "/authentication/flows") if f["alias"] == alias)

    def trust(self, name):
        provider = self.admin("GET", "/identity-provider/instances/company")
        cert = (self.dir / (name + ".crt")).read_text().strip().splitlines()[1:-1]
        provider["config"]["signingCertificate"] = "".join(cert)
        self.admin("PUT", "/identity-provider/instances/company", provider)

    def configure_broker(self):
        self.flow("company-otp", "auth-otp-form")
        browser = self.flow("company-only", "identity-provider-redirector", {"defaultProvider": "company"})
        metadata = ElementTree.fromstring(request("GET", self.metadata))
        sso = next(e.get("Location") for e in metadata.iter(MD + "SingleSignOnService")
                   if e.get("Binding").endswith("HTTP-Redirect"))
        self.admin("POST", "/identity-provider/instances", {"alias": "company", "providerId": "saml",
            "enabled": True, "trustEmail": False, "postBrokerLoginFlowAlias": "company-otp",
            "config": {"entityId": self.realm, "idpEntityId": metadata.get("entityID"), "singleSignOnServiceUrl": sso,
                "validateSignature": "true", "signingCertificate": metadata.find(".//" + DS + "X509Certificate").text.strip(),
                "wantAuthnRequestsSigned": "true", "wantAssertionsSigned": "true", "forceAuthn": "true",
                "postBindingAuthnRequest": "false", "postBindingResponse": "true", "signatureAlgorithm": "RSA_SHA256",
                "nameIDPolicyFormat": PERSISTENT, "principalType": "SUBJECT"}})
        sp = ElementTree.fromstring(request("GET", self.realm + "/broker/company/endpoint/descriptor"))
        acs = next(e.get("Location") for e in sp.iter(MD + "AssertionConsumerService") if e.get("Binding") == POST)
        sp_cert = sp.find(".//" + DS + "X509Certificate").text.strip()
        self.php(self.file("saml20-sp-remote.php", """<?php
$metadata['%s'] = ['AssertionConsumerService'=>[['Binding'=>'%s','Location'=>'%s','index'=>0]],
 'certData'=>'%s','validate.authnrequest'=>true,'saml20.sign.response'=>true,'saml20.sign.assertion'=>true];
""" % (sp.get("entityID"), POST, acs, sp_cert)), "metadata")
        self.add_broker_user("stable-employee", "broker@example.invalid", self.settings["broker_otp"])
        self.settings["member_subject"] = self.add_broker_user(
            "stable-member", "employee@example.invalid", self.settings["colleague_broker_otp"])
        callbacks = [self.settings["app"] + f"/auth/{provider}/callback" for provider in ("oidc", "oidc_step_up")]
        self.admin("POST", "/clients", {"clientId": "ixway", "protocol": "openid-connect", "publicClient": False,
            "standardFlowEnabled": True, "implicitFlowEnabled": False, "directAccessGrantsEnabled": False,
            "serviceAccountsEnabled": False, "fullScopeAllowed": False, "redirectUris": callbacks,
            "secret": self.settings["client_secret"], "attributes": {"pkce.code.challenge.method": "S256"},
            "authenticationFlowBindingOverrides": {"browser": browser}})
        client = "/clients/" + self.admin("GET", "/clients?clientId=ixway")[0]["id"]
        for scope in self.admin("GET", client + "/default-client-scopes"):
            if scope["name"] == "acr":
                self.admin("DELETE", client + "/default-client-scopes/" + scope["id"])
        for name, mapper, options in [
            ("identity_provider", "oidc-usersessionmodel-note-mapper", {"user.session.note": "identity_provider"}),
            ("acr", "oidc-hardcoded-claim-mapper", {"claim.value": "2"}),
        ]:
            self.admin("POST", client + "/protocol-mappers/models", {"name": name, "protocol": "openid-connect",
                "protocolMapper": mapper, "config": {"claim.name": name, "jsonType.label": "String",
                                                     "id.token.claim": "true", **options}})

    def add_broker_user(self, subject, contact, secret):
        self.admin("POST", "/users", {"username": subject, "enabled": True, "emailVerified": True,
            "email": contact, "firstName": "Local", "lastName": "Fixture",
            "credentials": [{"type": "otp", "secretData": json.dumps({"value": secret}),
                "credentialData": json.dumps({"subType": "totp", "digits": 6, "counter": 0,
                                               "period": 30, "algorithm": "HmacSHA1"})}],
            "federatedIdentities": [{"identityProvider": "company", "userId": subject,
                                     "userName": subject}]})
        return self.admin("GET", "/users?exact=true&username=" + subject)[0]["id"]
