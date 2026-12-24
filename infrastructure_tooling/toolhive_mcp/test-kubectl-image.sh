#!/usr/bin/env bash
# Check the kubectl image before a version bump merges. It runs in two places:
#   - the gateway's jwks-proxy sidecar (values.yaml, auth.jwksProxy.image), which every
#     sign-in to the gateway depends on
#   - the art-validation CronJob (../art_validation/k8s/cronjob.yaml), through a busybox shell
# What is checked:
#   1. both places pin the same image, and it reports the version its tag says
#   2. started with the sidecar's own arguments and restrictions, against a stand-in API
#      server, it serves the signing keys and refuses every other path and method
#   3. the busybox shell copied in beside it, as the CronJob does, can run it
# Not checked: the real API server, its token, or a real sign-in. The triage agent signs in
# to the gateway after the merge for that (.factory/risk.md). No secrets.
# Run by .github/workflows/kubectl-image.yml, or by hand on any Linux machine with Docker.
set -euo pipefail

cd "$(dirname "$0")"
cron=../art_validation/k8s/cronjob.yaml

fail() { echo "kubectl-image: $*" >&2; exit 1; }
only() { [[ -n "$1" && "$1" != *$'\n'* ]] || fail "expected one $2, found: ${1:-none}"; }

image=$(awk '$1 == "image:" && $2 ~ /\/kubectl:/ {print $2}' values.yaml "$cron" | sort -u)
only "$image" "kubectl image in values.yaml and cronjob.yaml together"
busybox=$(awk '$1 == "image:" && $2 ~ /\/busybox:/ {print $2}' "$cron" | sort -u)
only "$busybox" "busybox image in cronjob.yaml"
# The sidecar's arguments, from the chart itself, so this cannot test something else.
mapfile -t args < <(awk '/- name: jwks-proxy/ {on=1} on && $1 == "securityContext:" {exit} on && $1 == "-" && ($2 == "proxy" || $2 ~ /^--/) {sub(/^ *- /, ""); print}' templates/gateway/vmcp.yaml)
[[ ${#args[@]} -eq 6 && ${args[0]} == proxy ]] || fail "expected the jwks-proxy container's 6 arguments in vmcp.yaml, found: ${args[*]:-none}"
port=18001
args=("${args[@]/'{{ .Values.auth.jwksProxy.port }}'/$port}")
echo "kubectl-image: testing $image"

name="kubectl-ci-$$"; work=$(mktemp -d); stub=""; ok=0
cleanup() {
    [[ $ok -eq 1 ]] || docker logs --tail 40 "$name" 2>&1 || true
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker volume rm -f "$name" >/dev/null 2>&1 || true
    [[ -z "$stub" ]] || kill "$stub" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

# 1. the version
want=${image##*/kubectl:}; want=${want%%@*}
got=$(docker run --rm --network none "$image" version --client | awk '/^Client Version:/ {print $3}')
[[ "$got" == "$want" ]] || fail "the tag says $want and the binary says ${got:-nothing}"
echo "kubectl-image: version $got"

# 2. the sidecar. The stand-in API server answers every path, so a refusal is kubectl's own.
cat >"$work/api.py" <<'PY'
import http.server


class Api(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'{"keys":[{"kid":"ci"}]}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_POST = do_DELETE = do_PUT = do_GET

    def log_message(self, *args):
        pass


http.server.HTTPServer(("127.0.0.1", 18002), Api).serve_forever()
PY
python3 -I "$work/api.py" &
stub=$!
cat >"$work/config" <<'YAML'
apiVersion: v1
kind: Config
clusters: [{name: ci, cluster: {server: "http://127.0.0.1:18002"}}]
contexts: [{name: ci, context: {cluster: ci}}]
current-context: ci
YAML
chmod 755 "$work"; chmod 644 "$work/config"
docker run -d --name "$name" --network host --user 65532:65532 --read-only --cap-drop ALL \
    --security-opt no-new-privileges -e KUBECONFIG=/ci/config -v "$work/config:/ci/config:ro" \
    "$image" "${args[@]}" >/dev/null

url="http://127.0.0.1:$port"
status() { curl -s -o "$work/body" -m 10 -w '%{http_code}' "$@" || true; }
for _ in $(seq 30); do
    [[ $(status "$url/openid/v1/jwks") == 200 ]] && break
    sleep 1
done
[[ $(status "$url/openid/v1/jwks") == 200 ]] || fail "the signing keys were not served"
grep -q '"kid":"ci"' "$work/body" || fail "the answer is not the API server's"
for path in /api/v1/secrets /openid/v1/jwks/x /version /; do
    got=$(status "$url$path")
    [[ "$got" == 403 ]] || fail "GET $path answered $got, expected 403"
done
for method in POST PUT DELETE; do
    got=$(status -X "$method" "$url/openid/v1/jwks")
    [[ "$got" == 403 ]] || fail "$method on the signing keys answered $got, expected 403"
done
echo "kubectl-image: the sidecar serves the signing keys and refuses the rest"

# 3. the CronJob's shell
docker run --rm -v "$name:/tools" "$busybox" \
    sh -c 'cp /bin/busybox /tools/busybox && ln -sf busybox /tools/sh && ln -sf busybox /tools/grep'
# shellcheck disable=SC2016
docker run --rm --network none --user 65534:65534 --cap-drop ALL --security-opt no-new-privileges \
    -v "$name:/tools:ro" -e PATH=/tools:/bin:/usr/bin:/usr/local/bin -e WANT="$want" --entrypoint /tools/sh "$image" \
    -c 'kubectl version --client | grep -q "$WANT"' || fail "the busybox shell could not run kubectl"
echo "kubectl-image: the art-validation shell runs kubectl"
ok=1
