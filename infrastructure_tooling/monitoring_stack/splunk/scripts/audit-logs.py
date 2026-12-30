#!/usr/bin/env python3
"""Pull Tailscale and GitHub audit logs and send them to Splunk through Cribl's HEC input.

Streams (sourcetype, all index=audit):
  tailscale  tailscale:audit. The tailnet's configuration audit log
             (/tailnet/-/logging/configuration): devices, keys, users, the access
             policy, DNS. On every plan; kept 90 days. Network flow logs are a paid
             feature and are not collected.
  github     github:activity. Pushes, force pushes, branch creations and deletions and
             merged pull requests (/repos/{repo}/activity) for each repository in
             GITHUB_AUDIT_REPOS (default bmorri13/homelab, which Argo CD deploys from).

A stream without its credentials logs status=skip. tailscale needs an OAuth client
with only the logs:configuration:read scope. github needs none for a public
repository; a private one needs GITHUB_AUDIT_TOKEN, a fine-grained token with
read-only access to that repository.

The HTTP, checkpoint, env-file and redaction code is cloudflare-logs.py's, loaded from
this directory: each run asks again from 30 minutes before the newest event sent and
skips what it already sent, and a checkpoint only moves after Cribl accepted the events.
A first run goes back 29 days, a baseline for "first seen" searches.

TAILSCALE_AUDIT_CLIENT_ID=, TAILSCALE_AUDIT_CLIENT_SECRET=, GITHUB_AUDIT_REPOS=,
GITHUB_AUDIT_TOKEN= and CRIBL_HEC_TOKEN= are read from the env file (only those lines),
sent only to the service they belong to, and never logged.

Logs one line per stream to stdout (the journal under systemd, so index=infra
syslog.identifier=hl-audit-logs):
  audit logs: stream=<name> status=ok|skip|fail events=<n> error="<reason>"
"Audit logs - not collected" (85_homelab_ops) alerts on these. Exits 1 if any failed.

Runs as hl-audit-logs.service (systemd/), every 10 minutes from its timer. Python 3
standard library only. A dry run sends nothing and saves no state:
  audit-logs.py --dry-run --state-dir /tmp/audit-state
"""
import argparse
import datetime as dt
import hashlib
import importlib.util
import json
import os
import pathlib
import re
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("cloudflare_logs", pathlib.Path(__file__).with_name("cloudflare-logs.py"))
common = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(common)
common.USER_AGENT = "homelab-audit-logs/1"

SOURCETYPES = {"tailscale": "tailscale:audit", "github": "github:activity"}
INDEX = "audit"
BACKFILL = dt.timedelta(days=29)
DEFAULT_REPOS = "bmorri13/homelab"
ENV_NAMES = {"TAILSCALE_AUDIT_CLIENT_ID", "TAILSCALE_AUDIT_CLIENT_SECRET", "GITHUB_AUDIT_REPOS",
             "GITHUB_AUDIT_TOKEN", "CRIBL_HEC_TOKEN"}


def log(stream, status, events=0, error=""):
    error = re.sub(r"[\"\r\n]+", " ", str(error))[:300] if error else "none"
    print(f'audit logs: stream={stream} status={status} events={events} error="{error}"', flush=True)


def message(data):
    return str(data.get("message") or data.get("error") or "no detail")[:200] if isinstance(data, dict) else "no detail"


# ---- streams: each returns [(id, time, event)] ------------------------------------------

def tailscale(env, cp, until):
    client, secret = env.get("TAILSCALE_AUDIT_CLIENT_ID"), env.get("TAILSCALE_AUDIT_CLIENT_SECRET")
    if not client or not secret:
        raise common.Skip("no TAILSCALE_AUDIT_CLIENT_ID and TAILSCALE_AUDIT_CLIENT_SECRET")
    api = "https://api.tailscale.com/api/v2"
    form = urllib.parse.urlencode({"client_id": client, "client_secret": secret}).encode()
    status, data = common.request(f"{api}/oauth/token", {"Content-Type": "application/x-www-form-urlencoded"}, form)
    if status != 200 or not data.get("access_token"):
        raise RuntimeError(f"HTTP {status} getting an access token: {message(data)}")
    query = urllib.parse.urlencode({"start": common.iso(cp.start(BACKFILL)), "end": common.iso(until)})
    status, data = common.request(f"{api}/tailnet/-/logging/configuration?{query}",
                                  {"Authorization": f"Bearer {data['access_token']}"})
    if status != 200:
        raise RuntimeError(f"HTTP {status} on the configuration log: {message(data)}")
    out = []
    for r in data.get("logs") or []:
        t = common.parse_time(r.get("eventTime"))
        if t:
            # No event ID of its own: one change can log several events in a group.
            key = hashlib.sha256(json.dumps(r, sort_keys=True).encode()).hexdigest()[:32]
            out.append((key, t, common.scrub(r)))
    return out


def github_page(url, headers):
    """One page of a GitHub list and the URL of the next page, which is only in the Link
    header (common.request returns no headers)."""
    req = urllib.request.Request(url, headers={"User-Agent": common.USER_AGENT, **headers})
    try:
        with urllib.request.urlopen(req, timeout=common.TIMEOUT) as resp:
            link = re.search(r'<(https://api\.github\.com/[^>]+)>;\s*rel="next"', resp.headers.get("Link") or "")
            return json.loads(resp.read(common.MAX_BYTES)), link.group(1) if link else None
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"HTTP {e.code} {e.reason}") from None
    except urllib.error.URLError as e:
        raise RuntimeError(f"cannot reach api.github.com: {e.reason}") from None


def github(env, repo, cp, until):
    headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
    if env.get("GITHUB_AUDIT_TOKEN"):
        headers["Authorization"] = f"Bearer {env['GITHUB_AUDIT_TOKEN']}"
    since, out = cp.start(BACKFILL), []
    url = f"https://api.github.com/repos/{repo}/activity?per_page=100&direction=desc"
    for _ in range(common.MAX_PAGES):
        rows, url = github_page(url, headers)
        times = []
        for r in rows:
            t = common.parse_time(r.get("timestamp"))
            if not t:
                continue
            times.append(t)
            if since <= t <= until:
                actor = r.get("actor") or {}
                out.append((f"{repo}|{r.get('id')}", t, {
                    "repo": repo, "id": r.get("id"), "activity_type": r.get("activity_type"), "ref": r.get("ref"),
                    "before": r.get("before"), "after": r.get("after"), "timestamp": r.get("timestamp"),
                    "actor": {"login": actor.get("login"), "id": actor.get("id"), "type": actor.get("type")}}))
        if not url or not times or min(times) < since:
            return out
    raise RuntimeError(f"more than {common.MAX_PAGES} pages")


# ---- output and main ----------------------------------------------------------------------

def send(stream, events, token, context, samples):
    payload = [{"time": round(t.timestamp(), 3), "host": stream, "source": f"audit-logs:{stream}",
                "sourcetype": SOURCETYPES[stream], "index": INDEX, "event": e} for _, t, e in events]
    if context is None:   # dry run
        for e in payload[:samples]:
            text = re.sub(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", "<user>", json.dumps(e, sort_keys=True))
            print(f"[dry-run {stream}] " + re.sub(r"\b(?:\d{1,3}\.){3}\d{1,3}\b", "<ip>", text), flush=True)
        return
    for i in range(0, len(payload), common.HEC_BATCH):
        body = "\n".join(json.dumps(e, separators=(",", ":")) for e in payload[i:i + common.HEC_BATCH]).encode()
        status, data = common.request(common.HEC_URL, {"Authorization": f"Splunk {token}"}, body, context)
        if status != 200 or data.get("code", 0) != 0:
            raise RuntimeError(f"HEC: HTTP {status} {str(data.get('text', ''))[:100]}")


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--state-dir", default=os.environ.get("STATE_DIRECTORY", "/var/lib/hl-audit-logs"))
    p.add_argument("--env-file", default="/opt/splunk-stack/.env")
    p.add_argument("--streams", default=",".join(SOURCETYPES), help="comma-separated subset of " + ",".join(SOURCETYPES))
    p.add_argument("--dry-run", action="store_true", help="send nothing, save no state, print redacted samples")
    p.add_argument("--samples", type=int, default=2, help="events printed per stream in a dry run")
    args = p.parse_args()
    wanted = [s.strip() for s in args.streams.split(",") if s.strip()]
    if set(wanted) - set(SOURCETYPES):
        p.error("unknown stream")

    env = common.read_env(args.env_file, ENV_NAMES)
    if not args.dry_run and not env.get("CRIBL_HEC_TOKEN"):
        for s in wanted:
            log(s, "fail", error=f"no CRIBL_HEC_TOKEN in {args.env_file}")
        return 1
    context = None if args.dry_run else ssl.create_default_context(cafile=common.HEC_CA)
    state_path = os.path.join(args.state_dir, "state.json")
    if not args.dry_run:
        os.makedirs(args.state_dir, mode=0o700, exist_ok=True)
    state = common.load_state(state_path)
    until = common.now() - dt.timedelta(seconds=30)

    # (stream, checkpoint name, fetch): one checkpoint per repository, so one that
    # fails doesn't hold back or skip the others.
    jobs = {"tailscale": [("tailscale", lambda cp: tailscale(env, cp, until))],
            "github": [(f"github:{r}", lambda cp, r=r: github(env, r, cp, until))
                       for r in re.split(r"[,\s]+", env.get("GITHUB_AUDIT_REPOS") or DEFAULT_REPOS) if r]}
    failed = False
    for stream in wanted:
        total, errs, skipped = 0, [], ""
        for name, fetch in jobs[stream]:
            try:
                cp = common.Checkpoint(state.get(name))
                events = cp.new(fetch(cp))
                send(stream, events, env.get("CRIBL_HEC_TOKEN"), context, args.samples)
                cp.advance(events)
                state[name] = cp.dump()
                if not args.dry_run:
                    common.save_state(state_path, state)
                total += len(events)
            except common.Skip as e:
                skipped = str(e)
            except Exception as e:  # one source's failure never stops the others
                errs.append(f"{name}: {e}")
        if errs:
            log(stream, "fail", total, "; ".join(errs))
            failed = True
        else:
            log(stream, "skip" if skipped else "ok", total, skipped)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
