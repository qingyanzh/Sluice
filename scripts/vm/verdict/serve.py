# The subscription nodes.conf reads (http://127.0.0.1:8099/alpha.txt): a few share links.
# Started only after the first read has failed, so 重试 on the nodes page has something to read.
import http.server
BODY = "\n".join([
    "ss://YWVzLTEyOC1nY206cHc@hk1.alpha.example.net:20001#%F0%9F%87%AD%F0%9F%87%B0%20%E9%A6%99%E6%B8%AF%2001",
    "ss://YWVzLTEyOC1nY206cHc@hk2.alpha.example.net:20002#%F0%9F%87%AD%F0%9F%87%B0%20%E9%A6%99%E6%B8%AF%2002",
    "ss://YWVzLTEyOC1nY206cHc@jp1.alpha.example.net:20011#%F0%9F%87%AF%F0%9F%87%B5%20%E6%97%A5%E6%9C%AC%2001",
    "ss://YWVzLTEyOC1nY206cHc@us1.alpha.example.net:20021#%F0%9F%87%BA%F0%9F%87%B8%20%E7%BE%8E%E5%9B%BD%2001",
]).encode() + b"\n"
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.strip("/") != "alpha.txt":
            self.send_response(404); self.end_headers(); return
        self.send_response(200); self.send_header("Content-Length", str(len(BODY))); self.end_headers(); self.wfile.write(BODY)
    # The core's latency probe asks with HEAD (scripts/vm/verdict/policy.conf tests against this).
    def do_HEAD(self):
        ok = self.path.strip("/") == "alpha.txt"
        self.send_response(200 if ok else 404); self.send_header("Content-Length", str(len(BODY)) if ok else "0"); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 8099), H).serve_forever()
