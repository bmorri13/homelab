#!/usr/bin/env bash
# Upgrade ToolHive (the CRDs and the operator, together) from main's version to this
# branch's on a throwaway k3s, and go back again. At each step the gateway is built from
# the toolhive_mcp chart and asked, as each kind of caller, what it may see and do.
#
# It proves, with this repository's own charts and on k3s-01's Kubernetes version:
#   - the new CRDs accept every object toolhive_mcp renders, the switched-off UniFi one too
#   - the operator moves the gateway and its proxies to the new version, and they get ready
#     under the namespace's `restricted` Pod Security level and default-deny policies
#   - sign-in works through the JWKS sidecar; no token and a wrong audience are refused
#   - the Cedar policies hold: a client machine, an agent and an unlisted account each get
#     their own tools and nothing else (ci/check_gateway.py)
#   - a remote server on a private address still gets its token and is checked against the
#     CA, and an MCP server in the cluster still answers
#   - a revert of the merge works, with the new CRDs' objects in place
# It does not prove: the real Splunk (a stand-in answers, ci/splunk_stub.py), nor Cribl,
# Argo CD, Excalidraw and draw.io, which need credentials or the internet. Those are only
# checked against the CRDs here. No secrets.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=../../.github/scripts/throwaway-k3s.sh
source ../../.github/scripts/throwaway-k3s.sh

ns=toolhive-mcp clients=toolhive-clients audience=https://mcp.bmosan.com
stub=10.43.200.50

on_failure() {
  kubectl -n $ns get mcpservers,mcpremoteproxies,virtualmcpservers,mcpoidcconfigs,mcpgroups -o wide || true
  kubectl -n $ns get virtualmcpserver homelab -o json | jq '.status' || true
  kubectl -n toolhive-system logs deployment/toolhive-operator --tail=40 || true
  kubectl -n $ns logs deployment/homelab -c vmcp --tail=40 || true
  kubectl -n $ns logs deployment/splunk-agent --tail=20 || true
  kubectl -n splunk-stub logs deployment/splunk-stub --tail=20 || true
}

version_of() { sed -n 's/^    version: "\(.*\)"/\1/p' "$1/Chart.yaml"; }

make_stub() {
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=splunk-stub" -addext "subjectAltName=IP:$stub" \
    -keyout "$work/tls.key" -out "$work/tls.crt" 2>/dev/null
  kubectl create namespace splunk-stub
  kubectl -n splunk-stub create secret tls tls --cert="$work/tls.crt" --key="$work/tls.key"
  kubectl -n splunk-stub create configmap stub --from-file=stub.py=ci/splunk_stub.py
  # the Python image toolhive_mcp already runs
  local image
  image="$(awk '$1 == "image:" && $2 ~ /^python:/ {print $2; exit}' ../toolhive_mcp/values.yaml)"
  kubectl -n splunk-stub apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: splunk-stub}
spec:
  selector: {matchLabels: {app: splunk-stub}}
  template:
    metadata: {labels: {app: splunk-stub}}
    spec:
      containers:
        - name: stub
          image: $image
          command: [python3, -I, /stub/stub.py]
          readinessProbe: {tcpSocket: {port: 8089}}
          volumeMounts: [{name: stub, mountPath: /stub}, {name: tls, mountPath: /tls}]
      volumes:
        - {name: stub, configMap: {name: stub}}
        - {name: tls, secret: {secretName: tls}}
---
apiVersion: v1
kind: Service
metadata: {name: splunk-stub}
spec:
  clusterIP: $stub
  selector: {app: splunk-stub}
  ports: [{port: 8089}]
YAML
  kubectl -n splunk-stub rollout status deployment/splunk-stub --timeout=180s
}

check() { # <crds chart> <operator chart> <toolhive_mcp chart>
  local version want gateway address d names
  version="$(version_of "$2")"
  [[ "$(version_of "$1")" == "$version" ]] || die "the CRDs are $(version_of "$1") and the operator $version: they must move together"
  say "ToolHive $version"
  deploy "$1" toolhive-crds toolhive-system
  kubectl wait --for=condition=Established crd --all --timeout=60s >/dev/null
  deploy "$2" toolhive-operator toolhive-system
  kubectl -n toolhive-system rollout status deployment/toolhive-operator --timeout=300s

  # Every object as committed, and the UniFi server that is switched off, against the CRDs.
  # The client namespace has to be there for its ServiceAccounts to be judged.
  kubectl create namespace $clients --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1
  helm template toolhive-mcp "$3" -n $ns --set mcpServers.unifi-network.enabled=true >"$work/all.yaml"
  kubectl config set-context --current --namespace=$ns >/dev/null
  kubectl apply --server-side --force-conflicts --dry-run=server -f "$work/all.yaml" >"$work/dry.log" 2>&1 ||
    { grep -v serverside-applied "$work/dry.log" | tail -n 20; die "ToolHive $version refuses objects toolhive_mcp renders"; }
  if grep -i '^warning' "$work/dry.log"; then echo "(warnings from the API server, not failures)"; fi
  kubectl config set-context --current --namespace=default >/dev/null
  echo "ok   $version accepts all $(grep -c 'toolhive.stacklok.dev.*serverside-applied' "$work/dry.log") ToolHive objects as committed"

  # The gateway, with the stand-in for Splunk and without the servers that need more.
  kubectl -n $ns create secret generic splunk-mcp --from-literal="authorization=Bearer stub-client" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n $ns create secret generic splunk-agent-mcp --from-literal="authorization=Bearer stub-agent" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  gateway="$work/gateway"
  rm -rf "$gateway"
  cp -r "$3" "$gateway"
  cp "$work/tls.crt" "$gateway/files/homelab-ca.crt"
  address="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$node")"
  deploy "$gateway" toolhive-mcp $ns \
    --set mcpServers.cribl.enabled=false,mcpServers.argocd.enabled=false \
    --set remoteServers.excalidraw.enabled=false,remoteServers.drawio.enabled=false \
    --set "remoteServers.splunk.spec.remoteUrl=https://$stub:8089/services/mcp,remoteServers.splunk-agent.spec.remoteUrl=https://$stub:8089/services/mcp" \
    --set 'remoteServers.splunk.egress[0].cidr=10.42.0.0/15,remoteServers.splunk-agent.egress[0].cidr=10.42.0.0/15' \
    --set 'remoteServers.splunk.egress[0].ports[0]=8089,remoteServers.splunk-agent.egress[0].ports[0]=8089' \
    --set "networkPolicy.apiServer.cidrs[0]=$address/32,networkPolicy.apiServer.cidrs[1]=10.43.0.1/32"

  # The operator changes the Deployments a moment after it starts. Wait for the version,
  # then for the pods.
  names="homelab splunk splunk-agent toolhive-docs"
  for d in $names; do
    want="proxyrunner:v$version"
    [[ $d != homelab ]] || want="vmcp:v$version"
    for _ in $(seq 1 60); do
      kubectl -n $ns get "deployment/$d" -o jsonpath='{.spec.template.spec.containers[*].image}' 2>/dev/null | grep -qF "$want" && continue 2
      sleep 5
    done
    die "the operator did not move $d to $want"
  done
  for d in $names; do kubectl -n $ns rollout status "deployment/$d" --timeout=300s; done
  kubectl -n $ns rollout status statefulset/toolhive-docs --timeout=300s
  for _ in $(seq 1 60); do
    kubectl -n $ns get virtualmcpserver homelab -o json | jq -e '
      .status.phase == "Ready" and .status.backendCount == 3
      and ([.status.discoveredBackends[] | select(.status == "ready")] | length == 3)' >/dev/null && break
    sleep 5
  done
  # what Argo CD's Healthy reads
  kubectl -n $ns get mcpservers,mcpremoteproxies,virtualmcpservers -o json >"$work/objects.json"
  jq -e '.items | length == 4 and all(any(.status.conditions[]; .type == "Ready" and .status == "True"))' "$work/objects.json" >/dev/null ||
    { jq '.items[] | {kind, name: .metadata.name, status}' "$work/objects.json"; die "not every ToolHive object is Ready"; }

  kubectl -n $clients create serviceaccount stranger --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n $ns port-forward service/vmcp-homelab 14483:4483 >/dev/null 2>&1 &
  local forward=$!
  for _ in $(seq 1 30); do curl -s -o /dev/null http://127.0.0.1:14483/health && break; sleep 1; done
  TOKEN_CLIENT="$(kubectl -n $clients create token macbook-air --audience $audience)" \
    TOKEN_AGENT="$(kubectl -n $clients create token agent-sec --audience $audience)" \
    TOKEN_STRANGER="$(kubectl -n $clients create token stranger --audience $audience)" \
    TOKEN_AUDIENCE="$(kubectl -n $clients create token macbook-air --audience https://example.com)" \
    python3 -I ci/check_gateway.py http://127.0.0.1:14483/mcp || die "the gateway on ToolHive $version does not behave as configured"
  kill $forward
  wait $forward 2>/dev/null || true
}

start_k3s
kubectl -n kube-system wait --for=create deployment/traefik --timeout=180s
kubectl wait --for=create crd/middlewares.traefik.io --timeout=180s
no_external_secrets
make_stub

base_chart toolhive_crds; crds="$BASE"
base_chart toolhive_operator; operator="$BASE"
base_chart toolhive_mcp; mcp="$BASE"
check "$crds" "$operator" "$mcp"
check ../toolhive_crds . ../toolhive_mcp
say "going back to $(version_of "$operator")"
check "$crds" "$operator" "$mcp"
say "ok: ToolHive $(version_of "$operator") -> $(version_of .) and back"
