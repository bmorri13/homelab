# Alex Printer tracker (k3s-01)

`https://alexprinter.bmosan.com`: one page that counts how long a friend has not built
his printer, and the place where Cloudflare Tunnels were tried out. Source and image:
[bmorri13/alex_printer_build_counter](https://github.com/bmorri13/alex_printer_build_counter).

| Object | Purpose |
|---|---|
| Deployment `alexprinter`, Service `printer-service` | The site, port 3000. No data and no secrets. |
| Deployment `cloudflared`, ConfigMap `cloudflared-config` | Its own Cloudflare tunnel, the only way in. The token is the Secret `cf-token`, from `../eso_external_secrets_helm`. |

This chart replaces [cloudflare_tunnels_helm](https://github.com/bmorri13/cloudflare_tunnels_helm),
which ran both images as `latest`: a new build was only picked up when somebody restarted
the pod.

## Install

The namespace and `cf-token` come first ([rebuild order](../../docs/kubernetes/argocd.md#rebuild-order)). Then:

```bash
kubectl apply -f infrastructure_tooling/alexprinter/application.yaml
```

## New versions

Both images are held by digest in `values.yaml`.

1. Renovate opens a pull request here: for the site after each merge in its repository,
   without a waiting period, and for `cloudflared` three days after a release.
2. The [software-factory agent](../software_factory/README.md) merges it when the chart
   renders and the site answers now.
3. Argo CD rolls it out. The new pod must be ready before the old one goes.
4. The agent waits for Synced and Healthy, then opens the site's public address, which
   goes through the tunnel. If that keeps failing it merges the revert.

To put a version on hold, close Renovate's pull request.

## Checks

```bash
kubectl -n alexprinter get pods
curl -s -o /dev/null -w '%{http_code}\n' https://alexprinter.bmosan.com/   # 200
```
