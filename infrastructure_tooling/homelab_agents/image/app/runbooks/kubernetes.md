# Kubernetes audit detections (exec, RBAC, secrets, tokens, hand-made workloads, denied requests)

Source: `index=audit` k3s API audit. Platform controllers' reads aren't audited, so an audited secret read is a person or an application.

Who is who:
- `system:admin` from 127.0.0.1 with a kubectl user agent: the owner (or an agent they run) on k3s-01 over SSH. Check `index=infra eventtype=homelab_tailscale_ssh_command host=k3s-01` around the same time for the session and commands.
- `system:serviceaccount:argocd:*`: Argo CD syncing; correlate with Argo CD application events.
- `system:serviceaccount:toolhive-clients:agent-sec` / `agent-ops`: these agents. Their tokens come from the kubelet (not audited) and they have no Kubernetes API permissions, so any audited API request by them is unexpected.
- `system:serviceaccount:toolhive-mcp:homelab-vmcp`: the MCP gateway; about ten 403s a week listing configmaps is a known harmless RBAC gap.
- 401s carry no username (anonymous auth is off); group them by sourceIPs{}.
- Secret reads that are never reported (`hl_k8s_expected_secret_read`): Trivy Operator in `trivy-system` and getting `*-ghcr-pull` secrets by name, and the ARC kube-mode runner listing its own job secrets by label. Trivy or the ARC runner showing up in a secrets finding is outside that pattern (a list, another secret, another namespace) and worth a look.

Check:
- `index=audit user.username="<user>" earliest=-1h@h latest=+1h | stats count values(verb) values(objectRef.resource) by objectRef.namespace` to see the whole session.
- For exec: which pod, what command (requestURI has `command=`), and whether that matches maintenance the owner was doing. For an exec by `system:admin`, find the kubectl command with the hand-made workload search below, using the pod's name, or its Deployment's name when the pod's finds nothing (`kubectl exec deploy/<name>` never names the pod). If the command read or printed a credential (a secret file, the environment, a token, an export of configuration), say that the value may be in that session's output and put checking or rotating it in next_steps. Don't quote the value.
- For RBAC changes and hand-made workloads: was it later applied by Argo CD (same object, argocd user), or left behind? A privileged pod, hostPath mount or new cluster-admin binding by anything but system:admin is serious.
- For a hand-made workload by `system:admin`: find the command that made it by the object's name instead of reading the whole session. Search from ten minutes before the request to ten minutes after: `index=infra eventtype=homelab_tailscale_ssh_command host=k3s-01 command="*<object name>*" | table _time ts_user command`.
- For token mints: which service account; a token for a gateway client (toolhive-clients) by system:admin is the owner minting a client token.
