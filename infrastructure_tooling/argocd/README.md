# Argo CD

Argo CD itself, as it runs in the `argocd` namespace on k3s-01: the upstream non-HA install (`manifests/cluster-install`) at the release pinned in `kustomization.yaml`, with this cluster's changes:

- `argocd-cm` and `argocd-rbac-cm` are left out. The `argocd-config` app owns them (`../argocd_config`).
- `argocd-server` is a NodePort Service on 30447 (HTTP) and 31836 (HTTPS). There is no ingress.

Argo CD doesn't manage itself here: a bad sync of its own Deployments would leave nothing to fix it. Changes are applied by hand, so merging a change to this directory does nothing until it is applied. Renovate opens pull requests for patch releases of the running minor only, three days after the release (`renovate.json`): merge one, then apply it as below. Minor and major upgrades are started by hand.

## Access to this repository

Argo CD reads `bmorri13/homelab` as a GitHub App that has read access to its contents and nothing else. The `argocd-config` app builds the credential, the Secret `argocd/argocd-repo-homelab`, from Vault (`kv/argocd/github-app`, fields `app_id` and `private_key`). Argo CD uses it whenever the Secret exists, whether the repository is public or private.

To set it up, or to replace the App:

1. On GitHub, **Settings → Developer settings → GitHub Apps → New GitHub App**. Turn off **Webhook → Active**, and set **Repository permissions → Contents** to **Read-only**. Leave every other permission as it is, and allow installation on this account only.
2. **Install App**, choose **Only select repositories**, and pick `homelab`.
3. On the App's **General** page, note the **App ID** and choose **Generate a private key**. The browser downloads a `.pem` file.
4. Store both in Vault, with the App ID and the file's path filled in:

   ```bash
   APP_ID=1234567
   ssh root@k3s-01 '{ kubectl -n default get secret vault-token -o jsonpath={.data.token} | base64 -d; echo; cat; } |
     kubectl -n vault exec -i vault-0 -- sh -c "read -r VAULT_TOKEN; export VAULT_TOKEN; vault kv put kv/argocd/github-app app_id='"$APP_ID"' private_key=-"' < ~/Downloads/<app>.private-key.pem
   ```

5. Delete the `.pem` file. If the App ever needs another key, generate one: nothing else uses this one.
6. Load it now instead of within the hour, and check that it arrived:

   ```bash
   ssh root@k3s-01 'kubectl -n argocd annotate externalsecret argocd-repo-homelab force-sync=$(date +%s) --overwrite
     kubectl -n argocd get externalsecret argocd-repo-homelab'
   ```

If the key or the App ID is wrong, or the App is not installed on `homelab`, every Application from this repository shows `ComparisonError` and stops picking up changes. What is already deployed keeps running. Correct the App or the Vault entry, then repeat step 6.

## Applying a change

From a checkout of `main` on a machine with `kubectl` (it builds the manifests, k3s-01 applies them):

```bash
kubectl kustomize infrastructure_tooling/argocd > /tmp/argocd.yaml

# What would change
ssh root@k3s-01 'k3s kubectl diff --server-side --force-conflicts -f -' < /tmp/argocd.yaml

# Apply. Server-side apply is required from 3.3 on (the ApplicationSet CRD is too big
# for kubectl's last-applied annotation).
ssh root@k3s-01 'k3s kubectl apply --server-side --force-conflicts -f -' < /tmp/argocd.yaml
ssh root@k3s-01 'k3s kubectl -n argocd rollout status deploy && k3s kubectl -n argocd rollout status sts'
```

## Upgrading

1. Read the upgrade notes for every minor version crossed: `docs/operator-manual/upgrading/<from>-<to>.md` in the argo-cd repo.
2. Check the target release supports the cluster's Kubernetes version (`docs/operator-manual/tested-kubernetes-versions.md` at that tag).
3. Back up the Applications and projects: `ssh root@k3s-01 'k3s kubectl -n argocd exec deploy/argocd-server -- argocd admin export -n argocd' > argocd-backup.yaml`. This file contains repository credentials; keep it off Git and delete it after.
4. Change `?ref=` in `kustomization.yaml`, open a PR, and after merge apply as above.
5. Check every Application is `Synced` and `Healthy`, and the gateway's Argo CD MCP tools still answer (they use the `mcp-gateway` account's token, which survives upgrades because `argocd-secret` is kept).

Rollback: set `?ref=` back and apply again.
