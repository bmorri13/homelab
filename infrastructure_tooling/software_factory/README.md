# software-factory

The dependency-update triage agent, run as a CronJob. Its code and documentation are in the private repository `bmorri13/software-factory`; this directory only deploys it.

Every run, for each repository in `values.yaml`:

1. Checks the updates merged since the last run, by it or by a person: the workflow runs on the merge commit, and whether each Argo CD app the update deploys picked it up and is Synced and Healthy. It writes the result into the pull request's note and opens a revert if that failed. It merges that revert itself, once, only where the rule says `rollback` and only for an update it merged, and then checks that the previous version came back.
2. Triages the open Renovate and Dependabot pull requests against that repository's `.factory/risk.md` and posts one note on each.
3. Merges only what a rule in that risk file marks `merge`, and only when every check in code passes.

A run that finds nothing new calls no model.

## What it needs

| Vault path | Fields | What |
|---|---|---|
| `kv/software-factory/github-app` | `app_id`, `private_key` | GitHub App `bmorri13-software-factory`, installed on the repositories listed in `values.yaml` only |
| `kv/homelab-agents` | `claude_oauth_token` | The Claude credential the homelab agents use |
| `kv/apiary-ghcr-pull` | `username`, `token` | GHCR `read:packages`, for the private image |

The pod may `get` Argo CD Applications and `list` Jobs in `toolhive-clients`, and nothing else in Kubernetes. It has a read-only root filesystem and can reach only DNS, the API server, HTTPS on the internet, Phoenix, and what its probes ask.

**Probes.** A rule in the risk file can name one under `After merge`, to check that a component does its job and not only that its pod is up. The network policy opens five targets: AdGuard's DNS port, Authentik's server, Apiary, the ToolHive docs server and the MCP gateway (`networkPolicy.probes` here, and for the other side `networkPolicy.probeFrom` in `../apiary/values.yaml` and `networkPolicy.probePods` in `../toolhive_mcp/values.yaml`). At the gateway the pod is `software-factory`, with a short-lived ServiceAccount token and one tool: a read-only Splunk search. The model never gets that tool; code runs a fixed search with it.

## Alerts

Two Splunk searches (app `85_homelab_ops`, at :25 and :55) post to Slack:

- *Software factory - after-merge check failed*: a merged update did not pass its check. The card names what failed and links the revert. The revert waits for a person, unless the rule in `.factory/risk.md` says `rollback`: then the agent has merged it, and a second card says whether the previous version came back. One card per pull request for each of the two.
- *Software factory - not running or failing*: for one of the repositories, no run has finished for 90 minutes (three in a row), or every model call in the last 3 hours failed.

## Install

```bash
kubectl apply -f infrastructure_tooling/software_factory/application.yaml
```

## Operate

| To | Do |
|---|---|
| Stop every run | `suspend: true` in `values.yaml` |
| Keep the notes but stop all merging | `merge: false` on the repository in `values.yaml` |
| Stop merging one kind of update | Change `merge` to `comment` on its rule in `.factory/risk.md` |
| Run it now | `kubectl -n software-factory create job --from=cronjob/software-factory-bmorri13-homelab manual-1` |
| See a run step by step | `https://phoenix.bmosan.com`, project `software-factory`: each run is a session (its `run_id`), with one trace per pull request and one for the retro, each with its model requests and tool calls |
| See what a run did | `kubectl -n software-factory logs job/<name>`: one JSON line per pull request (`software_factory.triage`, `software_factory.validate`) |
| Add a repository | Install the GitHub App on it, add `.factory/risk.md` to it, add it to `repos`, and add it to the list in the *not running or failing* search |
