"""隔离的假 mihomo 控制器（Unix Socket），用于端到端演练自动切换。

不触碰真实 Clash、不改系统代理、不发真实网络请求：
站点探测由测试注入的闭包决定，控制器只负责版本 / 配置 / 拓扑 / 规则 / 连接 / 测速 / 写节点。

用法：python3 controller.py <unix-socket-path>
"""
from http.server import BaseHTTPRequestHandler
from socketserver import ThreadingUnixStreamServer
from urllib.parse import urlparse, unquote
import json
import sys

STATE = {
    "SITE": "fixture-broken",
    "MODEL": "fixture-original",
}
MODEL_FIXED = ""

NODES = ["fixture-broken", "fixture-working", "fixture-original", "fixture-next", "fixture-reserve"]

GROUPS = {
    "SITE": ["fixture-broken", "fixture-working"],
    "MODEL": ["fixture-original", "fixture-next", "fixture-reserve"],
}

# 五站与出口查询走 SITE 组；Antigravity 模型接口走独立的 MODEL 组。
RULES = [
    ("Domain", "daily-cloudcode-pa.googleapis.com", "MODEL"),
    ("DomainSuffix", "chatgpt.com", "SITE"),
    ("DomainSuffix", "api.openai.com", "SITE"),
    ("Domain", "gemini.google.com", "SITE"),
    ("Domain", "www.google.com", "SITE"),
    ("Domain", "accounts.google.com", "SITE"),
    ("Domain", "aistudio.google.com", "SITE"),
    ("Domain", "geminiweb-pa.clients6.google.com", "SITE"),
    ("DomainSuffix", "claude.ai", "SITE"),
    ("DomainSuffix", "gstatic.com", "SITE"),
    ("DomainSuffix", "googleapis.com", "SITE"),
    ("DomainSuffix", "cloudflare.com", "SITE"),
    ("Domain", "1.1.1.1", "SITE"),
]


def group(name):
    if name == "MODEL":
        return {"type": "URLTest", "now": MODEL_FIXED or STATE[name], "all": GROUPS[name], "fixed": MODEL_FIXED}
    return {"type": "Selector", "now": STATE[name], "all": GROUPS[name]}


def proxies():
    table = {name: group(name) for name in GROUPS}
    for node in NODES:
        table[node] = {"type": "Vless"}
    return table


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, value, code=200):
        body = json.dumps(value).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = urlparse(self.path).path
        name = unquote(path[len("/proxies/"):]) if path.startswith("/proxies/") else ""
        if path == "/version":
            self.reply({"version": "fixture"})
        elif path == "/configs":
            self.reply({"mixed-port": 7897, "mode": "rule"})
        elif path == "/proxies":
            self.reply({"proxies": proxies()})
        elif path == "/rules":
            self.reply({"rules": [{"type": t, "payload": p, "proxy": x} for t, p, x in RULES]})
        elif path == "/connections":
            self.reply({"connections": [
                {"metadata": {"host": "daily-cloudcode-pa.googleapis.com"},
                 "chains": [group("MODEL")["now"], "MODEL"]}
            ]})
        elif path == "/dns/query":
            self.reply({"Answer": []})
        elif name.endswith("/delay"):
            self.reply({"delay": 50})
        elif name in GROUPS:
            self.reply(group(name))
        elif name in NODES:
            self.reply({"type": "Vless"})
        else:
            self.send_error(404)

    def do_PUT(self):
        global MODEL_FIXED
        path = urlparse(self.path).path
        name = unquote(path[len("/proxies/"):]) if path.startswith("/proxies/") else ""
        if name not in GROUPS:
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        node = json.loads(self.rfile.read(length) or b"{}").get("name")
        if node not in GROUPS[name]:
            self.send_error(400)
            return
        if name == "MODEL":
            MODEL_FIXED = node
        else:
            STATE[name] = node
        self.reply({})

    def do_DELETE(self):
        global MODEL_FIXED
        if urlparse(self.path).path != "/proxies/MODEL":
            self.send_error(404)
            return
        MODEL_FIXED = ""
        self.reply({})

    def do_PATCH(self):
        if urlparse(self.path).path != "/configs":
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        payload = json.loads(self.rfile.read(length) or b"{}")
        if "mode" in payload:
            self.server.mode = payload["mode"]
        self.reply({})


class Server(ThreadingUnixStreamServer):
    mode = "rule"

    def get_request(self):
        connection, _ = super().get_request()
        return connection, ("local", 0)


if __name__ == "__main__":
    with Server(sys.argv[1], Handler) as server:
        server.serve_forever()
