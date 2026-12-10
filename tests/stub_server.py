#!/usr/bin/env python3
"""Offline stand-in for the BigBooks MCP server's discovery surface, used by tests/run.sh.

Standard library only; runs on Python 3.8+. Binds 127.0.0.1 on a free port, writes the port to
--port-file, and appends one JSON line per request (method, path, lower-cased headers, body) to --log.

In the default mode it answers so that check-server.sh's C1 to C11 pass for
http://127.0.0.1:<port>/v1/mcp/message (and for any MCP path ending in /v1/mcp/message, so a
prefixed URL such as /api/v1/mcp/message behaves like staging). --mode switches one behavior
(several may be given, comma-separated):

  post-200          POST without a token answers 200 instead of 401           (AC-32 a)
  no-www-auth       the 401 carries no WWW-Authenticate header                (AC-32 b)
  resource-no-path  the protected-resource document's resource has no path   (AC-32 c)
  as-empty          authorization_servers is []                               (AC-32 d)
  no-scopes         scopes_supported is absent                                (AC-32 e)
  pkce-plain        code_challenge_methods_supported is ["plain"]             (AC-32 f)
  secret-basic      token_endpoint_auth_methods_supported is ["client_secret_basic"] (AC-32 g)
  no-cimd           client_id_metadata_document_supported is absent          (AC-32 h)
  iss-false         authorization_response_iss_parameter_supported is false   (AC-32 i)
  mtls-true         tls_client_certificate_bound_access_tokens is true        (AC-32 j)
  issuer-mismatch   the AS metadata's issuer differs from authorization_servers[0] (AC-32 k)
  challenge-200     <prefix>/.well-known/openai-apps-challenge answers 200 "abc123" (AC-33)
  challenge-empty   the same path answers 200 with an empty body             (AC-33)
                    (otherwise that path answers 404, as prod does today)
  tools-missing     tools/list omits plan_debt_payoff                         (AC-34)
  tools-sse         tools/list answers text/event-stream, one page            (AC-34)
                    (otherwise tools/list is application/json over two pages, nextCursor on the first)
  hang              every request is read and never answered                  (AC-35, S2-AC-11)

In every mode but hang, GET /ok answers 200, GET /moved answers 302 with "Location: /login" and GET /gone
answers 404 (check-listing.sh, second spec S2-AC-6 to S2-AC-13); every other unknown path answers 404.

The authenticated MCP session accepts only "Authorization: Bearer tok-123"; initialize issues the
Mcp-Session-Id below, and tools/list without that id answers 400.
"""
import argparse
import json
import os
import socketserver
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = "tok-123"
SESSION_ID = "stub-session-5d1c"
MCP_SUFFIX = "/v1/mcp/message"
PRM_MARKER = "/.well-known/oauth-protected-resource"
CHALLENGE_SUFFIX = "/.well-known/openai-apps-challenge"

# The 30 names of the spec's B2 plus a few other published tools, so the list is not just the expected set.
REFERENCED = [
    "autofill_budgets", "check_transfer_pairs", "compare_scenarios", "find_duplicate_journals",
    "find_unusual_journals", "get_account_balances", "get_acting_party", "get_balance_sheet",
    "get_budget_performance", "get_cash_forecast", "get_income_statement", "get_liability_statistics",
    "get_month_end_projection", "get_party_members", "get_pending_entries", "get_upcoming_bills",
    "link_bank_transaction", "link_investment_transaction", "list_scenarios", "merge_journals", "plan_debt_payoff",
    "reconcile_bank_account", "reconcile_investment_account", "repair_transfer_pairs", "run_scenario",
    "save_category_budget", "search_accounts", "search_budget_categories", "search_journals", "set_acting_party",
]
OTHERS = ["get_accounts", "get_journal", "create_simple_journal", "calculate", "get_party_managers"]

LOCK = threading.Lock()


class StubServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, modes, log_path):
        super().__init__(address, Handler)
        self.modes = modes
        self.log_path = log_path

    def server_bind(self):
        # HTTPServer.server_bind resolves the host's FQDN, which stalls with no DNS; the tests run offline.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


class Handler(BaseHTTPRequestHandler):
    server_version = "BigBooksStub/1.0"

    def log_message(self, fmt, *args):  # keep the runner's output clean
        pass

    # ---- helpers -------------------------------------------------------------------------------

    def mode(self, name):
        return name in self.server.modes

    def base(self):
        return "http://127.0.0.1:%d" % self.server.server_port

    def read_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length).decode("utf-8", "replace") if length > 0 else ""

    def record(self, body):
        entry = {
            "method": self.command,
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body,
        }
        with LOCK:
            with open(self.server.log_path, "a") as log:
                log.write(json.dumps(entry) + "\n")

    def send(self, status, body=b"", content_type="application/json", headers=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode("utf-8")
        elif isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(status)
        if body or content_type != "application/json":
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def hang(self):
        time.sleep(300)

    # ---- POST: the MCP endpoint ----------------------------------------------------------------

    def do_POST(self):
        body = self.read_body()
        self.record(body)
        if self.mode("hang"):
            return self.hang()
        path = self.path.split("?", 1)[0]
        if not path.endswith(MCP_SUFFIX):
            return self.send(404, {"error": "not_found"})
        prefix = path[: -len(MCP_SUFFIX)]
        auth = self.headers.get("Authorization")
        try:
            message = json.loads(body) if body else {}
        except ValueError:
            message = {}
        if not auth:
            if self.mode("post-200"):
                return self.send(200, {"jsonrpc": "2.0", "id": message.get("id"), "result": {"protocolVersion": "2025-06-18"}})
            headers = {}
            if not self.mode("no-www-auth"):
                headers["WWW-Authenticate"] = (
                    'Bearer error="invalid_request", '
                    'error_description="No access token was provided in this request", '
                    'resource_metadata="%s%s%s%s"' % (self.base(), prefix, PRM_MARKER, MCP_SUFFIX)
                )
            return self.send(401, b"", headers=headers)
        if auth != "Bearer " + TOKEN:
            return self.send(401, b"", headers={"WWW-Authenticate": 'Bearer error="invalid_token"'})
        method = message.get("method")
        if method == "initialize":
            result = {
                "protocolVersion": "2025-06-18",
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "bigbooks-stub", "version": "1.0.0"},
            }
            return self.send(200, {"jsonrpc": "2.0", "id": message.get("id"), "result": result},
                             headers={"Mcp-Session-Id": SESSION_ID})
        if self.headers.get("Mcp-Session-Id") != SESSION_ID:
            return self.send(400, {"jsonrpc": "2.0", "id": message.get("id"),
                                   "error": {"code": -32000, "message": "missing or unknown Mcp-Session-Id"}})
        if method == "notifications/initialized":
            return self.send(202, b"")
        if method == "tools/list":
            names = list(REFERENCED) + OTHERS
            if self.mode("tools-missing"):
                names.remove("plan_debt_payoff")
            tools = [{"name": n, "title": n.replace("_", " ").title(), "inputSchema": {"type": "object"}} for n in names]
            cursor = (message.get("params") or {}).get("cursor")
            if self.mode("tools-sse"):
                payload = {"jsonrpc": "2.0", "id": message.get("id"), "result": {"tools": tools}}
                stream = "id: 1\nevent: message\ndata: %s\n\n" % json.dumps(payload)
                return self.send(200, stream, content_type="text/event-stream")
            half = len(tools) // 2
            if cursor is None:
                result = {"tools": tools[:half], "nextCursor": "page-2"}
            elif cursor == "page-2":
                result = {"tools": tools[half:]}
            else:
                return self.send(200, {"jsonrpc": "2.0", "id": message.get("id"),
                                       "error": {"code": -32602, "message": "unknown cursor"}})
            return self.send(200, {"jsonrpc": "2.0", "id": message.get("id"), "result": result})
        return self.send(200, {"jsonrpc": "2.0", "id": message.get("id"),
                               "error": {"code": -32601, "message": "method not found"}})

    # ---- GET: discovery documents --------------------------------------------------------------

    def do_GET(self):
        self.record("")
        if self.mode("hang"):
            return self.hang()
        path = self.path.split("?", 1)[0]
        base = self.base()
        if PRM_MARKER in path and path.endswith(MCP_SUFFIX):
            prefix = path[: path.index(PRM_MARKER)]
            doc = {
                "resource": base if self.mode("resource-no-path") else base + prefix + MCP_SUFFIX,
                "authorization_servers": [] if self.mode("as-empty") else [base],
                "bearer_methods_supported": ["header"],
                "resource_name": "BigBooks stub",
            }
            if not self.mode("no-scopes"):
                doc["scopes_supported"] = ["openid", "profile", "mcp"]
            return self.send(200, doc)
        if path == "/.well-known/oauth-authorization-server":
            doc = {
                "issuer": base + "/someone-else" if self.mode("issuer-mismatch") else base,
                "authorization_endpoint": base + "/oauth2/authorize",
                "token_endpoint": base + "/oauth2/token",
                "jwks_uri": base + "/oauth2/jwks",
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["plain"] if self.mode("pkce-plain") else ["S256"],
                "token_endpoint_auth_methods_supported":
                    ["client_secret_basic"] if self.mode("secret-basic") else ["client_secret_basic", "none"],
                "authorization_response_iss_parameter_supported": not self.mode("iss-false"),
            }
            if not self.mode("no-cimd"):
                doc["client_id_metadata_document_supported"] = True
            if self.mode("mtls-true"):
                doc["tls_client_certificate_bound_access_tokens"] = True
            return self.send(200, doc)
        if path == "/ok":
            return self.send(200, "ok", content_type="text/plain")
        if path == "/moved":
            return self.send(302, b"", headers={"Location": "/login"})
        if path == "/gone":
            return self.send(404, {"error": "not_found"})
        if path.endswith(CHALLENGE_SUFFIX):
            if self.mode("challenge-200"):
                return self.send(200, "abc123", content_type="text/plain")
            if self.mode("challenge-empty"):
                return self.send(200, b"", content_type="text/plain")
            return self.send(404, {"error": "not_found"})
        return self.send(404, {"error": "not_found"})


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--mode", default="", help="comma-separated behaviors, see the module docstring")
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--log", required=True)
    args = parser.parse_args()
    modes = set(m for m in args.mode.split(",") if m)
    server = StubServer(("127.0.0.1", 0), modes, args.log)
    open(args.log, "a").close()
    with open(args.port_file + ".tmp", "w") as out:
        out.write(str(server.server_port))
    os.rename(args.port_file + ".tmp", args.port_file)
    server.serve_forever()


if __name__ == "__main__":
    main()
