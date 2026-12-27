"""Exercise Ichor on loopback only. Run python3 tests/integration/test_plugins.py ."""
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from shutil import copyfile, copytree, ignore_patterns, which
from subprocess import run
from sys import argv
from tempfile import TemporaryDirectory
from threading import Thread

PROVIDERS = {
    "chatgpt": ("OPENAI_API_KEY", "https://api.openai.com", "/v1/responses"),
    "claude": ("ANTHROPIC_API_KEY", "https://api.anthropic.com", "/v1/messages"),
}
QUESTION = 'Which "train"? 🚆\n$HOME'
SECRET = "fake-plugin-key"


class Mock(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.server.calls.append((self.path, self.headers, self.rfile.read(int(self.headers["Content-Length"]))))
        code, data = self.server.reply
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def build(root, work, server, target="headless.main", output="ichor"):
    copyfile(root / "workspace.blood", work / "workspace.blood")
    for folder in ("apps", "engine", "packages", "plugins", "benchmarks"):
        copytree(root / folder, work / folder, ignore=ignore_patterns(".blood", "*.zip"))
    origin = f"http://127.0.0.1:{server.server_port}"
    for name, (_, remote, route) in PROVIDERS.items():
        plugin = work / "plugins" / name / "provider.blood"
        source = plugin.read_text()
        if source.count(remote + route) != 1:
            raise RuntimeError("Provider endpoint changed. Check loopback substitution.")
        plugin.write_text(source.replace(remote + route, origin + route))
    transport = work / "packages/networking/transport.blood"
    source = transport.read_text()
    if source.count('"=https"') != 1:
        raise RuntimeError("Transport changed. Check loopback substitution.")
    transport.write_text(source.replace('"=https"', '"=http"'))
    for path in work.rglob("*.blood"):
        if not path.name.endswith("_tests.blood") and "://" in path.read_text().replace(origin + "/", ""):
            raise RuntimeError(f"Unverified origin in {path}")
    blood = which("blood") or Path.home() / ".blood/bin/blood"
    run([blood, "build", target, "--opt", "3", "-o", output], cwd=work, check=True)


def exercise(work, server, name):
    key, _, route = PROVIDERS[name]
    args = ["./ichor", "--ask", name, "sample.html", QUESTION]
    env = {"PATH": os.defpath, "HOME": str(work), "NO_PROXY": "*"}

    def call(*extra):
        server.calls = []
        proc = run([*args, *extra], env=env, cwd=work, capture_output=True, text=True, timeout=10)
        assert SECRET not in proc.stdout + proc.stderr
        return proc

    preview = call("--preview")
    assert preview.returncode == 0 and not server.calls, preview.stderr
    expected = json.loads(preview.stdout)
    assert expected["model"] and "HIDDEN" not in preview.stdout
    if name == "chatgpt":
        assert expected["instructions"] and expected["store"] is False
        prompt = expected["input"]
        answer = {"status": "completed", "output": [
            {"type": "reasoning"}, {"type": "message", "role": "assistant",
             "content": [{"type": "output_text", "text": "The night train."}]}]}
    else:
        assert expected["system"] and expected["max_tokens"] > 0
        prompt = expected["messages"][0]["content"]
        answer = {"type": "message", "role": "assistant", "stop_reason": "end_turn",
                  "content": [{"type": "text", "text": "The night train."}]}
    assert isinstance(prompt, str) and QUESTION in prompt and "night train" in prompt
    assert call().returncode != 0 and not server.calls
    other = "ANTHROPIC_API_KEY" if name == "chatgpt" else "OPENAI_API_KEY"
    env[other] = "wrong-provider"
    assert call().returncode != 0 and not server.calls
    env[key] = "invalid\nheader"
    assert call().returncode != 0 and not server.calls
    env[key] = SECRET
    assert call("--invalid").returncode != 0 and not server.calls
    assert call("--preview").returncode == 0 and not server.calls
    server.reply = 200, json.dumps(answer).encode() + b'\n'
    success = call()
    assert success.returncode == 0 and success.stdout.strip() == "The night train.", success.stderr
    (path, headers, raw), = server.calls
    assert path == route and headers["Authorization"] == "Bearer " + SECRET
    assert headers.get_content_type() == "application/json" and json.loads(raw) == expected
    if name == "claude":
        assert headers["anthropic-version"]
    suffix = "OPENAI_MODEL" if name == "chatgpt" else "CLAUDE_MODEL"
    env["FLINT_" + suffix] = "previous-model"
    assert json.loads(call("--preview").stdout)["model"] == "previous-model" and not server.calls
    env["ICHOR_" + suffix] = "test-model"
    assert json.loads(call("--preview").stdout)["model"] == "test-model" and not server.calls
    for server.reply in [(302, b""), (429, b""), (401, b'{"error":{"message":"fake-plugin-key"}}'), (200, b'{'), (200, b'{}')]:
        failure = call()
        assert failure.returncode != 0 and failure.stderr and not failure.stdout and len(server.calls) == 1
    print(name, "passed preview, missing key, request, answer, model override, bad credentials, redirects, rate limits and malformed responses")


if __name__ == "__main__":
    if not __debug__ or len(argv) != 2:
        raise SystemExit(__doc__)
    with TemporaryDirectory() as tmp, HTTPServer(("127.0.0.1", 0), Mock) as server:
        work = Path(tmp)
        build(Path(argv[1]), work, server)
        (work / "sample.html").write_text('<style>aside{display:none}</style><aside>HIDDEN</aside><p>The night train.</p>')
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            for provider in PROVIDERS:
                exercise(work, server, provider)
        finally:
            server.shutdown()
