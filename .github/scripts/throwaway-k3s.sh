# Sourced by the upgrade tests (cert_manager, trivy_operator, toolhive_operator, authentik): a k3s in a container, on
# the version k3s-01 runs, and helpers to put this repository's charts on it.
# Needs docker, helm, kubectl and jq. Everything is removed on exit.
#
#   start_k3s [k3s server flags]
#   deploy <chart dir> <release> <namespace> [helm flags]   what Argo CD would apply, without Helm hooks
#   base_chart <chart dir>                     sets BASE to that chart as on main
#   no_external_secrets                        accepts ExternalSecret objects and does nothing with them
# BASE_REF (default origin/main) is what an upgrade starts from.
root="$(git rev-parse --show-toplevel)"
work="$(mktemp -d)"
node="throwaway-k3s-$$"
export KUBECONFIG="$work/kubeconfig"

say() { echo "== $*"; }
die() { echo "::error::$*" >&2; exit 1; }

finish() {
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    echo "::group::state of the test cluster"
    kubectl get pods -A -o wide || true
    kubectl get events -A --sort-by=.lastTimestamp 2>/dev/null | tail -n 40 || true
    declare -F on_failure >/dev/null && on_failure
    echo "::endgroup::"
  fi
  docker rm -fv "$node" >/dev/null 2>&1 || true
  rm -rf "$work"
  exit "$rc"
}
trap finish EXIT

start_k3s() {
  local version
  version="$(sed -n 's/^K3S_VERSION=//p' "$root/infrastructure_tooling/k3s_node/k3s-version")"
  say "k3s $version"
  docker run -d --name "$node" --privileged --tmpfs /run --tmpfs /var/run -p 127.0.0.1:6443:6443 \
    "docker.io/rancher/k3s:${version/+/-}" server --tls-san 127.0.0.1 --disable metrics-server "$@" >/dev/null
  for _ in $(seq 1 60); do
    if docker cp "$node:/etc/rancher/k3s/k3s.yaml" "$KUBECONFIG" 2>/dev/null &&
       kubectl get nodes 2>/dev/null | grep -q ' Ready '; then
      kubectl -n kube-system wait --for=create deployment/coredns --timeout=120s
      kubectl -n kube-system rollout status deployment/coredns --timeout=120s
      return
    fi
    sleep 2
  done
  docker logs --tail 40 "$node" || true
  die "k3s did not start"
}

deploy() {
  helm template "$2" "$1" -n "$3" "${@:4}" --include-crds --no-hooks --kube-version "$(kubectl version -o json | jq -r .serverVersion.gitVersion)" >"$work/render.yaml"
  kubectl get namespace "$3" >/dev/null 2>&1 || kubectl create namespace "$3"
  # The namespace for objects that name none. Not `apply -n`: that refuses the ones that
  # name another (cert-manager's leader election Roles are in kube-system).
  kubectl config set-context --current --namespace="$3" >/dev/null
  # Twice at most: objects of a kind whose CRD is in the same render need it to be ready
  if ! kubectl apply --server-side --force-conflicts -f "$work/render.yaml" >"$work/apply.log" 2>&1; then
    kubectl wait --for=condition=Established crd --all --timeout=60s >/dev/null
    kubectl apply --server-side --force-conflicts -f "$work/render.yaml" >"$work/apply.log" 2>&1 ||
      { grep -v serverside-applied "$work/apply.log" | tail -n 20; die "the render of $1 was refused"; }
  fi
  kubectl config set-context --current --namespace=default >/dev/null
}

base_chart() {
  local dir="infrastructure_tooling/$1"
  BASE=""
  git -C "$root" cat-file -e "${BASE_REF:-origin/main}:$dir/Chart.yaml" 2>/dev/null || return 0
  git -C "$root" archive "${BASE_REF:-origin/main}" "$dir" | tar -x -C "$work"
  # shellcheck disable=SC2034
  BASE="$work/$dir"
}

no_external_secrets() {
  kubectl apply -f - >/dev/null <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: externalsecrets.external-secrets.io}
spec:
  group: external-secrets.io
  names: {kind: ExternalSecret, plural: externalsecrets, singular: externalsecret}
  scope: Namespaced
  versions:
    - name: v1
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
YAML
  kubectl wait --for=condition=Established crd/externalsecrets.external-secrets.io --timeout=60s >/dev/null
}
