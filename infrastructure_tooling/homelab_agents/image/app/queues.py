"""The work queues. The runner, not the model, decides what each agent looks at:
these queries run through the gateway as the agent's own read-only identity, and
every row becomes an item with a stable dedupe key.

An item: key, source, title, severity (low|medium|high|critical), host, facts (dict of
the row as Splunk returned it), runbook (file name in runbooks/).
"""
import json
import re

SEV_RANK = {"low": 1, "medium": 2, "high": 3, "critical": 4}
WINDOW = "-2h"   # every run looks back this far; dedupe makes the overlap harmless


def _item(key, source, title, severity, host, facts, runbook):
    severity = severity if severity in SEV_RANK else "medium"
    return {"key": key, "source": source, "title": title, "severity": severity,
            "host": host or "", "facts": facts, "runbook": runbook}


def _first(value):
    return value[0] if isinstance(value, list) and value else (value or "")


def _top_severity(value):
    values = value if isinstance(value, list) else [value]
    return max((v for v in values if v in SEV_RANK), key=SEV_RANK.get, default="medium")


# ---- Security --------------------------------------------------------------------------

# First matching prefix wins: a specific name goes before the shorter prefix it shares.
DETECTION_RUNBOOKS = [
    ("HL - Kubernetes", "kubernetes.md"),
    ("HL - Vault", "vault.md"),
    ("HL - Decoy", "decoy.md"),
    ("HL - SSH", "logins.md"),
    ("HL - Proxmox guest destroyed", "proxmox.md"),
    ("HL - Proxmox user, token", "proxmox.md"),
    ("HL - Proxmox", "logins.md"),
    ("HL - Unraid logs stopped", "telemetry.md"),
    ("HL - Unraid", "logins.md"),
    ("HL - UniFi admin", "logins.md"),
    ("HL - Authentik admin object changed", "authentik-changes.md"),
    ("HL - Authentik", "logins.md"),
    ("HL - Splunk local login", "logins.md"),
    ("HL - Splunk configuration changed", "splunk-config.md"),
    ("HL - Splunk user or role changed", "splunk-config.md"),
    ("HL - Prompt injection", "prompt-injection.md"),
    ("HL - UniFi configuration", "unifi-config.md"),
    ("HL - Sensitive command", "host-commands.md"),
    ("HL - MCP gateway", "mcp-gateway.md"),
    ("HL - Host stopped", "telemetry.md"),
    ("HL - Log source stopped", "telemetry.md"),
    ("HL - Falco not running", "telemetry.md"),
    ("HL - Detection search failing", "detection-health.md"),
    ("HL - Isolated network", "isolated-network.md"),
    ("HL - Threat indicator", "threat-indicators.md"),
    ("HL - DNS lookup of a threat indicator", "threat-indicators.md"),
    ("HL - Threat feed", "threat-indicators.md"),
    ("HL - DNS lookup of a threat feed", "threat-indicators.md"),
    ("HL - Connection with a Tor exit node", "threat-indicators.md"),
    ("HL - Reported attacker IP", "threat-indicators.md"),
    ("HL - DNS", "dns.md"),
    ("HL - Cloudflare", "cloudflare.md"),
    ("HL - GitHub", "github.md"),
    ("HL - Tailscale", "tailscale.md"),
    ("HL - Web", "traefik.md"),
]

# Alerts that don't write to the homelab:detection queue. Each firing's results are
# read back with loadjob, and the alert's own suppression fields are the dedupe key.
# (key fields, host of the finding from the row, runbook, fixed severity or None,
# display title from the row)
ALERTS = {
    "Falco - AI agent finding": (("agent_host", "rule"), lambda r: _first(r.get("agent_host")), "falco.md", None,
                                 lambda r: f"Falco (AI agent): {_first(r.get('rule'))}"),
    "Falco - runtime finding": (("finding_host", "rule"), lambda r: _first(r.get("finding_host")), "falco.md", None,
                                lambda r: f"Falco: {_first(r.get('rule'))}"),
    # src_host is whoever touched the canary; the alert's rows don't carry the canary's
    # own host, which is the VM that runs it (infrastructure_tooling/opencanary).
    "Honeypot - connection to OpenCanary": (("src_host",), lambda r: "docker-compose-02", "honeypot.md", "high",
                                            lambda r: f"Honeypot touched by {_first(r.get('src_host'))}"),
    "Secret leak - unmasked credential in indexed events": (("format", "index", "host"), lambda r: _first(r.get("host")),
                                                            "secret-leak.md", "high",
                                                            lambda r: f"Unmasked {_first(r.get('format'))} in index {_first(r.get('index'))}"),
}


# Findings from the weekly detection validation (infrastructure_tooling/art_validation)
# are checked by "Splunk - detection validation failed" instead of being triaged. A row
# matches only if every field that identifies it equals what one of the tests produces;
# a test added there needs its row added here.
ART_RUNNER = "system:serviceaccount:art-validation:art-runner"
# k3s-01 tests (k8s/art-validation.sh): detection -> the object it reports.
VALIDATION_K8S = {
    "HL - Kubernetes workload created by hand": "art-validation/pods/art-validation-target",
    "HL - Kubernetes exec, attach or port-forward into a pod": "art-validation/pods/art-validation-target/exec",
    "HL - Kubernetes secrets read by a person or application": "art-validation/secrets/art-validation-secret",
    "HL - Kubernetes service account token minted": "art-validation/serviceaccounts/art-runner/token",
    "HL - Kubernetes RBAC role or binding changed": "art-validation/rolebindings/art-validation-rb",
    "HL - Kubernetes anonymous or denied API requests": "nodes",
}
# ubuntu-desktop-01 tests (host/art-validation): the commands its local sudo runs,
# with or without the path sudo logs.
VALIDATION_SUDO = [re.compile(c) for c in (
    r"(/usr/sbin/)?useradd -M -r -s /usr/sbin/nologin -c art-validation art-validation",
    r"(/usr/bin/)?crontab /usr/local/lib/art-validation/work/art-validation\.cron",
    r"(/usr/bin/)?crontab -r",
    r"(/usr/sbin/)?userdel art-validation",
    r"(/usr/bin/|/bin/)?bash -c '?history -c # art-validation'?",
)]
VALIDATION_FALCO = ("ubuntu-desktop-01", "Read sensitive file untrusted", "art-validation-cat /etc/shadow")
# ubuntu-desktop-01 tests: the canary rows of hl_threat_indicators.csv and of the feed
# lookup hl_ti_feed_indicators.csv (RFC 5737 documentation addresses) written to the
# journal. detection -> (host, src).
VALIDATION_INDICATORS = {
    "HL - Threat indicator IP seen in logs": ("ubuntu-desktop-01", "198.51.100.73"),
    "HL - Threat feed IP seen in logs": ("ubuntu-desktop-01", "198.51.100.74"),
}


def _count(r):
    try:
        return int(_first(r.get("count")))
    except (TypeError, ValueError):
        return 0


def _is_validation(r):
    """A homelab:detection row produced by the validation tests."""
    name, host = r.get("detection", ""), _first(r.get("host"))
    if host == "k3s-01" and name in VALIDATION_K8S:
        return _first(r.get("user")) == ART_RUNNER and _first(r.get("object")) == VALIDATION_K8S[name]
    if name in VALIDATION_INDICATORS and host == VALIDATION_INDICATORS[name][0]:
        return _first(r.get("src")) == VALIDATION_INDICATORS[name][1]
    if host == "ubuntu-desktop-01" and name == "HL - Sensitive command run over SSH or sudo":
        if _first(r.get("src")) != "local" or _first(r.get("object")) != "command":
            return False
        # detail lists at most five distinct commands; with five, count shows none were cut.
        cmds = _first(r.get("detail")).split(" || ")
        if len(cmds) >= 5 and _count(r) != len(cmds):
            return False
        # A bare crontab -r on its own names nothing of the test's.
        return (all(any(p.fullmatch(c) for p in VALIDATION_SUDO) for c in cmds)
                and not all(VALIDATION_SUDO[2].fullmatch(c) for c in cmds))
    return False


def _is_validation_alert(name, host, r):
    """A Falco alert row produced by the validation tests."""
    if name != "Falco - runtime finding":
        return False
    details = r.get("details")
    details = details if isinstance(details, list) else [details]
    want_host, want_rule, want_cmd = VALIDATION_FALCO
    return host == want_host and _first(r.get("rule")) == want_rule and all(d == want_cmd for d in details)


def security(gw):
    items = []
    rows = gw.splunk(
        "search index=security sourcetype=homelab:detection | eval host=mvindex(host, 0) "
        "| table _time detection severity technique tactic host user src object detail count first_seen last_seen",
        WINDOW)
    for r in rows:
        if _is_validation(r):
            continue
        name = r.get("detection", "")
        runbook = next((f for prefix, f in DETECTION_RUNBOOKS if name.startswith(prefix)), "general.md")
        key = "|".join(["hl", name, *(_first(r.get(k)) for k in ("host", "user", "src", "object"))])
        items.append(_item(key, "detection", name, r.get("severity"), r.get("host"), r, runbook))

    names = ", ".join(json.dumps(n) for n in ALERTS)
    fired = gw.splunk(
        f"search index=_audit action=alert_fired ss_name IN ({names}) | dedup sid | table _time ss_name sid",
        WINDOW)
    for f in fired:
        name = f["ss_name"]
        fields, host_of, runbook, fixed_severity, display = ALERTS[name]
        sid = f["sid"].replace('"', "")
        for r in gw.splunk(f'| loadjob "{sid}"', WINDOW):
            parts = [_first(r.get(k)) for k in fields]
            host = host_of(r)
            if _is_validation_alert(name, host, r):
                continue
            title = display(r)
            severity = fixed_severity or _top_severity(r.get("severity"))
            items.append(_item("|".join(["alert", name, *parts]), "alert", title, severity, host, r, runbook))
    return _dedupe(items)


# ---- Operations ------------------------------------------------------------------------

OPS_CHECKS = [
    # (name, SPL, key fields, severity rule, runbook)
    ("Filesystem nearly full",
     "| mstats latest(system.filesystem.utilization) as u where index=metrics earliest=-15m by host mountpoint "
     "| where u>0.85 | eval used_pct=round(u*100,1) | table host mountpoint used_pct",
     ("host", "mountpoint"), lambda r: "high" if float(r["used_pct"]) >= 95 else "medium", "capacity.md"),
    ("Proxmox storage nearly full",
     "| mstats latest(proxmox_storage_used) as used latest(proxmox_storage_total) as total "
     "where index=metrics earliest=-15m by node storage | where total>0 AND used/total>0.85 "
     "| eval used_pct=round(used/total*100,1), host=node | table host storage used_pct",
     ("host", "storage"), lambda r: "high" if float(r["used_pct"]) >= 95 else "medium", "capacity.md"),
    ("CPU saturated for 30 minutes",
     "| mstats avg(system.cpu.utilization) as idle where index=metrics state=idle earliest=-30m by host "
     "| eval busy_pct=round((1-idle)*100,1) | where busy_pct>90 | table host busy_pct",
     ("host",), lambda r: "medium", "capacity.md"),
    ("Memory nearly exhausted for 30 minutes",
     "| mstats avg(system.memory.utilization) as u where index=metrics state=used earliest=-30m by host "
     "| eval used_pct=round(u*100,1) | where used_pct>92 | table host used_pct",
     ("host",), lambda r: "medium", "capacity.md"),
    ("Kubernetes workload not fully available for 15 minutes",
     "| mstats max(k8s.deployment.available) as have latest(k8s.deployment.desired) as want "
     "where index=metrics earliest=-15m by k8s.namespace.name k8s.deployment.name "
     "| rename k8s.deployment.name as workload | eval kind=\"Deployment\" "
     "| append [| mstats max(k8s.statefulset.ready_pods) as have latest(k8s.statefulset.desired_pods) as want "
     "where index=metrics earliest=-15m by k8s.namespace.name k8s.statefulset.name "
     "| rename k8s.statefulset.name as workload | eval kind=\"StatefulSet\"] "
     "| append [| mstats max(k8s.daemonset.ready_nodes) as have latest(k8s.daemonset.desired_scheduled_nodes) as want "
     "where index=metrics earliest=-15m by k8s.namespace.name k8s.daemonset.name "
     "| rename k8s.daemonset.name as workload | eval kind=\"DaemonSet\"] "
     "| where have<want | rename k8s.namespace.name as namespace | eval host=\"k3s-01\" "
     "| table host namespace kind workload want have",
     ("namespace", "kind", "workload"), lambda r: "high" if float(r["have"]) == 0 else "medium", "kubernetes-health.md"),
    ("Kubernetes containers restarting",
     "| mstats max(k8s.container.restarts) as mx min(k8s.container.restarts) as mn where index=metrics earliest=-1h "
     "by k8s.namespace.name k8s.pod.name k8s.container.name | eval restarts=mx-mn | where restarts>=3 "
     "| rename k8s.namespace.name as namespace k8s.pod.name as pod k8s.container.name as container "
     "| eval host=\"k3s-01\" | table host namespace pod container restarts",
     ("namespace", "container", "pod"), lambda r: "medium", "kubernetes-health.md"),
    ("Kubernetes pods stuck outside Running",
     "| mstats latest(k8s.pod.phase) as p min(k8s.pod.phase) as pmin earliest_time(k8s.pod.phase) as first "
     "latest_time(k8s.pod.phase) as last where index=metrics earliest=-15m by k8s.namespace.name k8s.pod.name "
     "| where p!=2 AND p!=3 AND pmin!=2 AND 'k8s.namespace.name'!=\"arc-runners\" "
     # seen for 5+ minutes and still reported: skips pods that are just starting (CronJob runs) and deleted ones
     "AND first<=relative_time(now(),\"-5m\") AND last>=relative_time(now(),\"-5m\") "
     "| eval phase=case(p==1,\"Pending\",p==4,\"Failed\",true(),\"Unknown\") "
     "| rename k8s.namespace.name as namespace k8s.pod.name as pod | eval host=\"k3s-01\" "
     "| table host namespace pod phase",
     ("namespace", "pod"), lambda r: "medium", "kubernetes-health.md"),
    ("Docker containers restarting",
     "| mstats max(container.restarts) as mx min(container.restarts) as mn where index=metrics earliest=-1h "
     "by host container.name | eval restarts=mx-mn | where restarts>=3 "
     "| rename container.name as container | table host container restarts",
     ("host", "container"), lambda r: "medium", "docker.md"),
    ("Splunk scheduled searches skipped or failing",
     "search index=_internal sourcetype=scheduler status IN (skipped, failed, delegated_remote_error) "
     "| stats count values(reason) as reasons by app savedsearch_name status "
     "| eval host=\"security-tooling-01\" | table host app savedsearch_name status count reasons",
     ("app", "savedsearch_name", "status"), lambda r: "medium", "splunk-health.md"),
]


def operations(gw):
    items = []
    for name, spl, fields, severity, runbook in OPS_CHECKS:
        earliest = "-1h" if spl.startswith("search") else "-30m"
        for r in gw.splunk(spl, earliest):
            parts = [_first(r.get(k)) for k in fields]
            title = f"{name}: {' / '.join(str(p) for p in parts if p)}"
            items.append(_item("|".join(["ops", name, *map(str, parts)]), "check", title,
                               severity(r), _first(r.get("host")), r, runbook))

    apps = json.loads(gw.call("argocd_list_applications", {})).get("items", [])
    for a in apps:
        name = a["metadata"]["name"]
        status = a.get("status", {})
        sync = status.get("sync", {}).get("status", "Unknown")
        health = status.get("health", {}).get("status", "Unknown")
        facts = {"app": name, "sync": sync, "health": health,
                 "revision": status.get("sync", {}).get("revision", ""),
                 "path": a["spec"].get("source", {}).get("path", "")}
        if health not in ("Healthy", "Progressing"):
            items.append(_item(f"ops|argocd-health|{name}|{health}", "argocd", f"Argo CD app {name} is {health}",
                               "high" if health in ("Degraded", "Missing") else "medium", "k3s-01", facts, "argocd.md"))
        if sync == "OutOfSync":
            items.append(_item(f"ops|argocd-sync|{name}", "argocd", f"Argo CD app {name} is OutOfSync",
                               "low", "k3s-01", facts, "argocd.md"))
    return _dedupe(items)


def _dedupe(items):
    seen = {}
    for item in items:
        if item["key"] not in seen or SEV_RANK[item["severity"]] > SEV_RANK[seen[item["key"]]["severity"]]:
            seen[item["key"]] = item
    return sorted(seen.values(), key=lambda i: -SEV_RANK[i["severity"]])


COLLECTORS = {"sec": security, "ops": operations}
