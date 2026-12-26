#!/usr/bin/env bash
# Upgrade Authentik from main's version to this branch's on a throwaway k3s, and go back
# again. At each step a test user logs in and uses the login for Splunk (ci/check_login.py).
#
# It proves, with this chart, its blueprints and its database on k3s-01's Kubernetes version:
#   - the chart and the server image are the same version, and server and worker start under
#     the namespace's `restricted` Pod Security level
#   - every blueprint applies, this repository's and Authentik's own
#   - a login needs the password and a second factor; a user, its password and its
#     authenticator app made on the old version still work on the new one
#   - Splunk gets a signed answer with the user, the role and the same certificate, at the
#     address it is set to use; Cribl and Phoenix stay closed without a login
#   - a revert of the merge works on the database the new version has changed. Only within a
#     release series (2026.11.x): between series Authentik supports no way back, so there the
#     old version is not tried and the merge is a person's decision
# It does not prove: that Splunk itself accepts the answer, a passkey, or your own users and
# their data. No secrets: every password and key is made here and thrown away.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=../../.github/scripts/throwaway-k3s.sh
source ../../.github/scripts/throwaway-k3s.sh

ns=authentik
export USERNAME=ci-user PASSWORD
PASSWORD="$(openssl rand -hex 16)"

on_failure() {
  local d
  kubectl -n $ns get pods -o json | jq -c '.items[] | {pod: .metadata.name, last: [.status.containerStatuses[]? | .lastState]}' || true
  for d in server worker; do
    echo "--- authentik-$d, the run before and this one"
    { kubectl -n $ns logs deployment/authentik-$d --previous 2>/dev/null; kubectl -n $ns logs deployment/authentik-$d; } |
      grep -vE '/-/health/|"level": ?"(info|debug)"' | cut -c1-700 | tail -n 60 || true
  done
  kubectl -n $ns logs statefulset/authentik-postgres --tail=20 || true
}

version_of() { sed -n '/name: authentik$/,$ s/^    version: //p' "$1/Chart.yaml"; }

# Run Python inside Authentik. Its own log lines go to the same place, so ours are marked.
ak() { kubectl -n $ns exec -i deployment/authentik-worker -- ak shell -c "$1" 2>"$work/ak.err" | sed -n 's/^CI://p'; }

check() { # <chart dir> [helm flags]
  local version got
  version="$(version_of "$1")"
  say "Authentik $version"
  deploy "$1" authentik $ns "${@:2}"
  kubectl -n $ns rollout status statefulset/authentik-postgres --timeout=300s
  kubectl -n $ns rollout status deployment/authentik-server --timeout=600s
  kubectl -n $ns rollout status deployment/authentik-worker --timeout=600s
  for d in server worker; do
    kubectl -n $ns get deployment/authentik-$d -o jsonpath='{.spec.template.spec.containers[0].image}' | grep -qF ":$version@" ||
      die "the chart is $version and authentik-$d runs another version"
  done
  got="$(ak 'from authentik import VERSION; print("CI:" + VERSION)' || true)"
  [[ -z "$got" || "$got" == "$version" ]] || die "authentik says it is $got, not $version"

  if [[ ! -e "$work/state.json" ]]; then make_user; fi

  # Every blueprint, applied by this version. The worker does it on start and hourly.
  for _ in $(seq 1 90); do
    got="$(ak '
from authentik.blueprints.models import BlueprintInstance as B
rows = [(b.path, b.status) for b in B.objects.filter(enabled=True)]
ours = [p for p, s in rows if "homelab" in p and s == "successful"]
print("CI:%d %d %s" % (len(ours), len(rows), " ".join(sorted(p + "=" + s for p, s in rows if s != "successful"))))' || true)"
    [[ "$got" =~ ^4\ [0-9]+\ $ ]] && break
    sleep 5
  done
  [[ "$got" =~ ^4\ [0-9]+\ $ ]] || die "not every blueprint applied (ours, all, the others): $got"
  echo "ok   all $(cut -d' ' -f2 <<<"$got") blueprints applied, 4 of them this repository's"

  kubectl -n $ns port-forward service/authentik-server 19000:80 >/dev/null 2>&1 &
  local forward=$!
  for _ in $(seq 1 60); do curl -sf -o /dev/null http://127.0.0.1:19000/-/health/ready/ && break; sleep 2; done
  python3 -I ci/check_login.py http://127.0.0.1:19000 "$work/state.json" || die "logging in on Authentik $version does not work as configured"
  kill $forward
  wait $forward 2>/dev/null || true
}

# What README.md has a person do once: the signing keypair, and a user in the admins group.
make_user() {
  for _ in $(seq 1 60); do
    [[ "$(ak 'from authentik.core.models import Group; print("CI:%d" % Group.objects.filter(name="authentik Admins").count())' || true)" == 1 ]] && break
    sleep 5
  done
  [[ "$(ak "
import datetime, json
from cryptography import x509
from cryptography.x509.oid import NameOID
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from authentik.blueprints.v1.importer import Importer
from authentik.crypto.models import CertificateKeyPair
from authentik.core.models import Group, User
key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'splunk-saml-signing')])
now = datetime.datetime.now(datetime.timezone.utc)
cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
    .serial_number(x509.random_serial_number()).not_valid_before(now - datetime.timedelta(minutes=5))
    .not_valid_after(now + datetime.timedelta(days=2)).sign(key, hashes.SHA256()))
kp, _ = CertificateKeyPair.objects.get_or_create(name='splunk-saml-signing')
kp.certificate_data = cert.public_bytes(serialization.Encoding.PEM).decode()
kp.key_data = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()).decode()
kp.save()
# a blueprint, because how Authentik stores a password changes between versions
importer = Importer.from_string(json.dumps({'version': 1, 'metadata': {'name': 'ci-user'}, 'entries': [{
    'model': 'authentik_core.user', 'identifiers': {'username': '$USERNAME'},
    'attrs': {'name': 'CI User', 'email': 'ci@example.com', 'password': '$PASSWORD'}}]}))
assert importer.apply(), 'the blueprint with the test user was refused'
Group.objects.get(name='authentik Admins').users.add(User.objects.get(username='$USERNAME'))
print('CI:made')")" == made ]] || { tail -n 20 "$work/ak.err"; die "could not make the signing keypair and the test user"; }
  # splunk.yaml was applied before there was a keypair, and Authentik applies a blueprint
  # again only when its file changes. README.md, "What a rebuild without a dump costs".
  kubectl -n $ns exec deployment/authentik-worker -- ak apply_blueprint mounted/cm-authentik-homelab-blueprints/splunk.yaml >"$work/apply.out" 2>&1 ||
    { tail -n 20 "$work/apply.out"; die "splunk.yaml does not apply a second time"; }
}

start_k3s
kubectl -n kube-system wait --for=create deployment/traefik --timeout=180s
kubectl wait --for=create crd/middlewares.traefik.io --timeout=180s
no_external_secrets
kubectl create namespace $ns
kubectl label namespace $ns pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest
kubectl -n $ns create secret generic authentik-credentials --from-literal="secret_key=$(openssl rand -hex 32)" \
  --from-literal="postgres_password=$(openssl rand -hex 16)" --from-literal="bootstrap_password=$(openssl rand -hex 16)"

base_chart authentik
old="$(version_of "$BASE")" new="$(version_of .)"
# The address, for a main from before values.yaml had it: an empty database needs one
check "$BASE" --set authentik.authentik.web.base_url=https://auth.bmosan.com
check .
if [[ "${old%.*}" != "${new%.*}" ]]; then
  say "ok: Authentik $old -> $new. Another release series, so there is no way back but the nightly dump"
  exit 0
fi
say "going back to $old"
check "$BASE"
say "ok: Authentik $old -> $new and back"
