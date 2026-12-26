"""Ask the gateway, as each kind of caller, what it may see and do (../test-upgrade.sh).

    check_gateway.py <gateway url>      tokens come from the environment: TOKEN_CLIENT,
                                        TOKEN_AGENT, TOKEN_STRANGER, TOKEN_AUDIENCE

The answers expected here follow from toolhive_mcp/values.yaml (auth and authz).
Standard library only.
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

URL = sys.argv[1]
bad = []


class Refused(Exception):
    pass


class Session:
    def __init__(self, token):
        self.token, self.session, self.n = token, None, 0
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "ci", "version": "1"}})
        self.rpc("notifications/initialized", notify=True)

    def rpc(self, method, params=None, notify=False):
        self.n += 1
        body = {"jsonrpc": "2.0", "method": method, **({} if params is None else {"params": params}), **({} if notify else {"id": self.n})}
        req = urllib.request.Request(URL, data=json.dumps(body).encode(), headers={
            "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
            **({"Authorization": f"Bearer {self.token}"} if self.token else {}),
            **({"Mcp-Session-Id": self.session} if self.session else {})})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                self.session = r.headers.get("Mcp-Session-Id") or self.session
                text = r.read().decode()
        except urllib.error.HTTPError as e:
            raise Refused(f"HTTP {e.code}") from e
        if notify:
            return None
        chunks = [text] if text.lstrip().startswith("{") else [
            "\n".join(line[5:].lstrip() for line in event.splitlines() if line.startswith("data:")) for event in re.split(r"\r?\n\r?\n", text)]
        for chunk in chunks:
            msg = json.loads(chunk) if chunk.strip() else {}
            if msg.get("id") == self.n:
                if "error" in msg:
                    raise Refused(str(msg["error"].get("message"))[:120])
                return msg["result"]
        raise OSError(f"{method}: no reply to our request: {text[:200]!r}")

    def tools(self):
        return {t["name"] for t in self.rpc("tools/list").get("tools") or []}

    def call(self, name, **arguments):
        got = self.rpc("tools/call", {"name": name, "arguments": arguments})
        text = " ".join(c.get("text", "") for c in got.get("content") or [])
        if got.get("isError"):
            raise Refused(text[:120])
        return text


def check(what, ok, got=""):
    print(("ok   " if ok else "FAIL ") + what + ("" if ok else f": {got}"))
    if not ok:
        bad.append(what)


def allowed(who, session, name, expect, **arguments):
    try:
        text = session.call(name, **arguments)
        check(f"{who} may call {name}", expect in text, text[:200])
    except Refused as e:
        check(f"{who} may call {name}", False, f"refused: {e}")


def denied(who, session, name, **arguments):
    try:
        check(f"{who} may not call {name}", False, session.call(name, **arguments)[:200])
    except Refused:
        check(f"{who} may not call {name}", True)


for who, token in (("a caller without a token", None), ("a token for another audience", os.environ["TOKEN_AUDIENCE"])):
    try:
        Session(token)
        check(f"{who} is turned away", False, "a session was started")
    except Refused as e:
        check(f"{who} is turned away", str(e) == "HTTP 401", e)

DOCS = {"toolhive-docs_query_docs", "toolhive-docs_get_chunk"}
ask = {"query": "How do I run an MCP server in Kubernetes?"}

WANT = DOCS | {"splunk_splunk_get_indexes", "splunk_splunk_run_query"}

# A gateway that has just restarted can be Ready before it has found every server behind it,
# and a session keeps the tools it started with. Two minutes is enough; longer is a fault.
deadline = time.monotonic() + 120
while True:
    client = Session(os.environ["TOKEN_CLIENT"])
    seen = client.tools()
    if WANT <= seen or time.monotonic() > deadline:
        break
    time.sleep(5)
check("a client machine sees the docs and Splunk tools", WANT <= seen, sorted(seen))
check("a client machine does not see the agents' Splunk or a tool nobody vouched for",
      not any(t.startswith("splunk-agent_") for t in seen) and "splunk_splunk_delete_everything" not in seen, sorted(seen))
allowed("a client machine", client, "toolhive-docs_query_docs", "MCP", **ask)
allowed("a client machine", client, "splunk_splunk_get_indexes", "ran as mcp-gateway")
allowed("a client machine", client, "splunk_splunk_run_query", "ran as mcp-gateway")
denied("a client machine", client, "splunk_splunk_delete_everything")
denied("a client machine", client, "splunk-agent_splunk_run_query")
denied("a client machine", client, "splunk-agent_splunk_get_indexes")

agent = Session(os.environ["TOKEN_AGENT"])
seen = agent.tools()
check("the security agent sees only its own tools", seen == {"splunk-agent_splunk_run_query", "splunk-agent_splunk_get_indexes"}, sorted(seen))
allowed("the security agent", agent, "splunk-agent_splunk_run_query", "ran as mcp-agent")
denied("the security agent", agent, "splunk-agent_splunk_delete_everything")
denied("the security agent", agent, "splunk_splunk_run_query")
denied("the security agent", agent, "splunk_splunk_get_indexes")
denied("the security agent", agent, "toolhive-docs_query_docs", **ask)

try:
    stranger = Session(os.environ["TOKEN_STRANGER"])
except Refused:
    check("an unlisted ServiceAccount is turned away", True)
else:
    try:
        seen = stranger.tools()
    except Refused:
        seen = set()
    check("an unlisted ServiceAccount sees no tools", not seen, sorted(seen))
    denied("an unlisted ServiceAccount", stranger, "toolhive-docs_query_docs", **ask)
    denied("an unlisted ServiceAccount", stranger, "splunk_splunk_get_indexes")

sys.exit(f"{len(bad)} of the gateway's answers are wrong" if bad else 0)
