#!/usr/bin/env bash
# Upgrade cert-manager from main's version to this branch's on a throwaway k3s, and go
# back again. After each step it must issue a certificate the way every *.bmosan.com
# ingress gets one: an annotated Ingress, a ClusterIssuer and an ACME order, here against
# Pebble (Let's Encrypt's test server) in the cluster.
#
# It proves: the controller, webhook and cainjector start on k3s-01's Kubernetes version
# with this chart's values; the bmosan-cert issuer as committed is accepted and registers
# an ACME account; orders complete; an upgrade does not reissue certificates that are
# still good (Let's Encrypt limits those); and a revert of the merge works.
# It does not prove the Cloudflare DNS-01 step: that needs the real token.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=../../.github/scripts/throwaway-k3s.sh
source ../../.github/scripts/throwaway-k3s.sh

pebble=ghcr.io/letsencrypt/pebble:2.10.3
release=cert-manager-k3s ns=cert-manager
# A name that resolves to Traefik inside the cluster, so the HTTP-01 check can answer.
host=traefik.kube-system.svc.cluster.local

on_failure() {
  kubectl get clusterissuers,certificates,orders,challenges -A || true
  kubectl describe clusterissuers,orders,challenges -A | tail -n 60 || true
  kubectl -n $ns logs deployment/$release --tail=40 || true
}

version_of() { sed -n 's/^    version: //p' "$1/Chart.yaml"; }

install() { # <chart dir>
  local version d
  version="$(version_of "$1")"
  say "cert-manager $version"
  deploy "$1" $release $ns
  for d in $release $release-cainjector $release-webhook; do
    kubectl -n $ns rollout status "deployment/$d" --timeout=180s
    kubectl -n $ns get "deployment/$d" -o jsonpath='{.spec.template.spec.containers[0].image}' | grep -qF ":$version" ||
      die "$d does not run $version"
  done
  # the issuer is refused without its Cloudflare token: this one is never used
  kubectl -n $ns create secret generic cf-api-token --from-literal=cf-api-token=not-a-token --dry-run=client -o yaml |
    kubectl apply -f - >/dev/null
  # the webhook answers a moment after its pod is ready
  for _ in $(seq 1 30); do apply_issuers >/dev/null 2>&1 && break; sleep 3; done
  apply_issuers
  kubectl wait --for=condition=Ready clusterissuer/bmosan-cert clusterissuer/pebble --timeout=120s
}

apply_issuers() {
  # the real issuer, pointed at Pebble, without the real address (these logs are public)
  sed 's#^\( *\)server: .*#\1server: https://pebble.pebble.svc.cluster.local:14000/dir\n\1skipTLSVerify: true#; s#email: .*#email: ci@example.com#' \
    ../eso_external_secrets_helm/templates/cluster-issuer.yaml | kubectl apply -f -
  kubectl apply -f - <<'YAML'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: pebble}
spec:
  acme:
    server: https://pebble.pebble.svc.cluster.local:14000/dir
    skipTLSVerify: true
    privateKeySecretRef: {name: pebble-account}
    solvers:
      - http01: {ingress: {ingressClassName: traefik}}
YAML
}

serial() { kubectl get secret "$1-tls" -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -serial; }

issue() { # <name>
  kubectl apply -f - >/dev/null <<YAML
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: $1
  annotations: {cert-manager.io/cluster-issuer: pebble}
spec:
  ingressClassName: traefik
  tls: [{hosts: [$host], secretName: $1-tls}]
  rules: [{host: $host, http: {paths: [{path: /$1, pathType: Prefix, backend: {service: {name: kubernetes, port: {number: 443}}}}]}}]
YAML
  for _ in $(seq 1 30); do kubectl get "certificate/$1-tls" >/dev/null 2>&1 && break; sleep 2; done
  kubectl wait --for=condition=Ready "certificate/$1-tls" --timeout=240s
  kubectl get secret "$1-tls" -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -issuer -ext subjectAltName |
    tee "$work/cert.txt"
  grep -q Pebble "$work/cert.txt" || die "the certificate is not from Pebble"
  grep -qF "$host" "$work/cert.txt" || die "the certificate is not for the name asked for"
}

start_k3s
kubectl -n kube-system wait --for=create deployment/traefik --timeout=180s
kubectl -n kube-system rollout status deployment/traefik --timeout=180s
kubectl create namespace pebble
kubectl -n pebble create deployment pebble --image=$pebble --port=14000
kubectl -n pebble set env deployment/pebble PEBBLE_VA_NOSLEEP=1 PEBBLE_VA_ALWAYS_VALID=1
kubectl -n pebble expose deployment pebble --port=14000
kubectl -n pebble rollout status deployment/pebble --timeout=120s

base_chart cert_manager
if [[ -z "$BASE" ]]; then
  say "main has no chart here yet: only this branch's version is tested"
  install .
  issue only
  exit 0
fi
install "$BASE"
issue before
was="$(serial before)"
install .
issue after
sleep 30
[[ "$(serial before)" == "$was" ]] || die "the upgrade reissued a certificate that was still good"
say "going back to $(version_of "$BASE")"
install "$BASE"
issue back
[[ "$(serial before)" == "$was" && -n "$(serial after)" ]] || die "going back reissued a certificate that was still good"
say "ok: $(version_of "$BASE") -> $(version_of .) and back"
