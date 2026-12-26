"""A stand-in for Splunk's MCP server in the ToolHive upgrade test (../test-upgrade.sh).

TLS, a bearer token for each of the two Splunk users, and three tools: one that says it
only reads, one that says it changes things, and one that says nothing. A tool answers
with the user it ran as, so the test can tell a call that arrived from one that did not.
Standard library only.
"""
import http.server
import json
import ssl

USERS = {"Bearer stub-client": "mcp-gateway", "Bearer stub-agent": "mcp-agent"}
TOOLS = [{"name": name, "description": name, "inputSchema": {"type": "object", "properties": {}}, **more} for name, more in (
    ("splunk_get_indexes", {"annotations": {"readOnlyHint": True}}),
    ("splunk_run_query", {"annotations": {"readOnlyHint": False, "destructiveHint": True}}),
    ("splunk_delete_everything", {}))]


class Mcp(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, body=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        if data:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.reply(405)

    do_DELETE = do_GET

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        user = USERS.get(self.headers.get("Authorization", ""))
        if not user:
            return self.reply(401)
        ask = json.loads(body)
        method, params = ask.get("method"), ask.get("params") or {}
        print(user, method, params.get("name", ""), flush=True)
        if "id" not in ask:
            return self.reply(202)
        if method == "initialize":
            result = {"protocolVersion": params.get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}},
                      "serverInfo": {"name": "splunk-stub", "version": "1"}}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            result = {"content": [{"type": "text", "text": f"{params.get('name')} ran as {user}"}]}
        elif method == "ping":
            result = {}
        else:
            return self.reply(200, {"jsonrpc": "2.0", "id": ask["id"], "error": {"code": -32601, "message": "unknown method"}})
        self.reply(200, {"jsonrpc": "2.0", "id": ask["id"], "result": result})

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("0.0.0.0", 8089), Mcp)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/tls/tls.crt", "/tls/tls.key")
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
