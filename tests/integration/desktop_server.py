"""Run desktop tests with a loopback website for Ichor's native Bloodletter renderer."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from subprocess import run
from sys import argv
from threading import Thread


class Website(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/broken":
            self.close_connection = True
            return
        if self.path == "/":
            self.send_response(302)
            self.send_header("Location", "/first")
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        if self.path == "/first":
            self.wfile.write(b'<title>First</title><a href="/second">Next</a>')
        else:
            self.wfile.write(b'<title>Second</title><a href="/broken">Broken</a>')


with ThreadingHTTPServer(("127.0.0.1", 0), Website) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    run([*argv[1:], f"http://127.0.0.1:{server.server_port}/"], check=True, timeout=60)
