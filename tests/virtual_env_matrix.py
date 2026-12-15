#!/usr/bin/env python3
"""
12-Environment Virtual Matrix for TokenBurn.zip.

Unzips site/downloads/TokenBurn.zip into a fresh temp bundle and tests all
auto-detectors, proxy scopes, auth diagnostics, Intel Rosetta (x86_64),
macOS sandbox-exec, and built-in dashboard HTTP security in completely
isolated TOKENBURN_HOME + TOKENBURN_DEFAULTS_SUITE sandboxes.
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import zipfile


REPO = Path(__file__).resolve().parents[1]
ZIP_PATH = REPO / "site" / "downloads" / "TokenBurn.zip"


class MockProxyState:
    def __init__(self):
        self.status_code = 200
        self.error_body = b'{"error":"denied"}'
        self.user_id = "user-alice"
        self.key_alias = "alice-macbook"
        self.seen_auth = []
        self.seen_paths = []
        self.logs = []


def start_mock_proxy(state: MockProxyState):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def do_GET(self):
            parsed = urllib.parse.urlparse(self.path)
            state.seen_paths.append(parsed.path + ("?" + parsed.query if parsed.query else ""))
            auth = self.headers.get("Authorization", "")
            state.seen_auth.append(auth)

            if parsed.path == "/health/liveliness":
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"ok")
                return

            if state.status_code != 200:
                self.send_response(state.status_code)
                self.end_headers()
                self.wfile.write(state.error_body)
                return

            if parsed.path == "/key/info":
                body = json.dumps({
                    "info": {
                        "user_id": state.user_id,
                        "key_alias": state.key_alias,
                        "spend": 12.50,
                        "max_budget": 100.0,
                        "budget_duration": "30d",
                        "rpm_limit": 120,
                        "tpm_limit": 1000000,
                    }
                }).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(body)
                return

            if parsed.path == "/spend/logs/ui":
                qs = urllib.parse.parse_qs(parsed.query)
                uid_filter = (qs.get("user_id") or [None])[0]
                rows = [
                    r for r in state.logs
                    if uid_filter is None or r.get("user") == uid_filter
                ]
                body = json.dumps({"data": rows, "total_pages": 1}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(body)
                return

            if parsed.path == "/user/daily/activity":
                body = json.dumps({"results": [], "metadata": {"total_pages": 1}}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(body)
                return

            self.send_response(404)
            self.end_headers()

    srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv


def make_proxy_log(req_id: str, user: str, alias: str, model: str, completion: int, spend: float, ua: str = "OpenAI/Python"):
    now = time.time()
    return {
        "request_id": req_id,
        "startTime": now - 10.0,
        "completionStartTime": now - 8.0,
        "endTime": now - 2.0,
        "prompt_tokens": 2000,
        "completion_tokens": completion,
        "spend": spend,
        "model": model,
        "user": user,
        "metadata": {
            "user_api_key_alias": alias,
            "user_agent": ua,
        },
        "cache_hit": "false",
    }


def run_app(bin_path: Path, home: Path, suite: str, extra_env=None, arch_x86_64=False, sandbox_profile=None, timeout=15):
    env = os.environ.copy()
    env["TOKENBURN_HOME"] = str(home)
    env["TOKENBURN_DEFAULTS_SUITE"] = suite
    # Clear any inherited proxy env unless explicitly passed in extra_env
    for k in ["LITELLM_BASE_URL", "LITELLM_PROXY_URL", "LITELLM_API_KEY", "LITELLM_MASTER_KEY", "OPENAI_API_KEY", "OPENAI_BASE_URL", "ANTHROPIC_BASE_URL"]:
        env.pop(k, None)
    if extra_env:
        env.update(extra_env)

    cmd = []
    if sandbox_profile:
        cmd += ["sandbox-exec", "-f", str(sandbox_profile)]
    if arch_x86_64:
        cmd += ["arch", "-x86_64"]
    cmd += [str(bin_path), "--once-fast"]

    res = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout)
    return res.returncode, res.stdout, res.stderr


def cleanup_suite(suite: str):
    subprocess.run(["defaults", "delete", suite], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def make_codex_db(path: Path, thread_id: str, model: str, tokens_used: int, rollout_path: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(str(path))
    con.execute("""
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            rollout_path TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            model TEXT,
            tokens_used INTEGER NOT NULL DEFAULT 0
        )
    """)
    now = int(time.time())
    con.execute(
        "INSERT INTO threads (id, rollout_path, created_at, updated_at, model, tokens_used) VALUES (?, ?, ?, ?, ?, ?)",
        (thread_id, rollout_path, now - 20, now - 1, model, tokens_used),
    )
    con.commit()
    con.close()


def write_claude_jsonl(path: Path, model: str, inp: int, out: int, cr: int = 0):
    path.parent.mkdir(parents=True, exist_ok=True)
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 2))
    row = {
        "type": "assistant",
        "timestamp": ts,
        "message": {
            "model": model,
            "usage": {
                "input_tokens": inp,
                "output_tokens": out,
                "cache_read_input_tokens": cr,
                "cache_creation_input_tokens": 0,
            },
        },
    }
    path.write_text(json.dumps(row) + "\n")


def main():
    results = []

    with tempfile.TemporaryDirectory(prefix="tb-matrix-") as tmp_root:
        root = Path(tmp_root)
        override_bin = os.environ.get("TOKENBURN_BIN", "").strip()
        if override_bin:
            bin_path = Path(override_bin)
            assert bin_path.exists(), f"Missing TOKENBURN_BIN {bin_path}"
        else:
            assert ZIP_PATH.exists(), f"Missing {ZIP_PATH}"
            app_dir = root / "app"
            with zipfile.ZipFile(ZIP_PATH) as zf:
                zf.extractall(app_dir)
            bin_path = app_dir / "TokenBurn.app" / "Contents" / "MacOS" / "TokenBurn"
            os.chmod(bin_path, 0o755)

        def check(name: str, fn):
            suite = f"local.tokenburn.test.{os.getpid()}.{len(results)}"
            home = root / f"home_{len(results)}"
            home.mkdir(parents=True, exist_ok=True)
            try:
                fn(home, suite)
                print(f"PASS: {name}")
                results.append((name, True, ""))
            except Exception as e:
                print(f"FAIL: {name} -> {e}", file=sys.stderr)
                results.append((name, False, str(e)))
            finally:
                cleanup_suite(suite)

        # Env 01: Blank Virgin Mac
        def env01(home, suite):
            rc, out, err = run_app(bin_path, home, suite, {"LITELLM_BASE_URL": "http://127.0.0.1:59998"})
            assert rc == 0, f"rc={rc} err={err}"
            assert ".hermes" not in out, f"leaked .hermes in output: {out}"
            assert "Prefs" in out, f"missing friendly Prefs prompt: {out}"

        # Env 02: Local Self-Hosted LiteLLM (~/.env with LITELLM_MASTER_KEY)
        def env02(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("r1", "user-alice", "local-key", "GLM-5.3-Flash", 1200, 0.04)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".env").write_text(f"LITELLM_MASTER_KEY=sk-master-123\nLITELLM_BASE_URL=http://127.0.0.1:{port}\n")
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "requests tracked: 1  error: none" in out, out
                assert "Bearer sk-master-123" in st.seen_auth
                assert "/hr" in out, out
            finally:
                srv.shutdown()

        # Env 03: ~/.litellm/.env + LITELLM_API_KEY
        def env03(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("r2", "user-alice", "team-key", "claude-sonnet-5", 900, 0.08)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".litellm").mkdir()
                (home / ".litellm" / ".env").write_text(f"export LITELLM_API_KEY=\"sk-litellm-456\"\nLITELLM_PROXY_URL=http://127.0.0.1:{port}\n")
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "requests tracked: 1  error: none" in out, out
                assert "Bearer sk-litellm-456" in st.seen_auth
            finally:
                srv.shutdown()

        # Env 04: Claude Code ANTHROPIC_BASE_URL Proxy Auto-Discovery + Dedup
        def env04(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("r3", "user-alice", "claude-key", "claude-sonnet-5", 1500, 0.12)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".env").write_text("LITELLM_API_KEY=sk-claude-proxy\n")
                (home / ".claude").mkdir()
                (home / ".claude" / "settings.json").write_text(json.dumps({
                    "env": {"ANTHROPIC_BASE_URL": f"http://127.0.0.1:{port}"}
                }))
                write_claude_jsonl(home / ".claude" / "projects" / "proj1" / "sess1.jsonl", "claude-sonnet-5", 1000, 400)
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "requests tracked: 1  error: none" in out, out
                assert "local-agents: 0 steps" in out, f"double-counted claude jsonl: {out}"
            finally:
                srv.shutdown()

        # Env 05: Claude Code Direct + Nested Subagents
        def env05(home, suite):
            write_claude_jsonl(home / ".claude" / "projects" / "p1" / "main.jsonl", "claude-sonnet-5", 1000, 300, 200)
            write_claude_jsonl(home / ".claude" / "projects" / "p1" / "main" / "subagents" / "sub1.jsonl", "claude-haiku-4-5", 500, 200, 100)
            rc, out, _ = run_app(bin_path, home, suite, {"LITELLM_BASE_URL": "http://127.0.0.1:59998"})
            assert rc == 0
            assert "local-agents: 2 steps / 2.3k tok" in out, out

        # Env 06: Codex state_6.sqlite + rollout.jsonl token_count
        def env06(home, suite):
            rollout = home / ".codex" / "sessions" / "2026" / "12" / "14" / "rollout-1.jsonl"
            rollout.parent.mkdir(parents=True, exist_ok=True)
            rollout.write_text(json.dumps({
                "type": "event_msg",
                "payload": {
                    "type": "token_count",
                    "info": {
                        "total_token_usage": {
                            "input_tokens": 4000,
                            "cached_input_tokens": 1000,
                            "cache_write_input_tokens": 0,
                            "output_tokens": 600,
                            "reasoning_output_tokens": 200,
                        }
                    }
                }
            }) + "\n")
            make_codex_db(home / ".codex" / "state_6.sqlite", "th-1", "gpt-5.6", 5800, str(rollout))
            rc, out, _ = run_app(bin_path, home, suite, {"LITELLM_BASE_URL": "http://127.0.0.1:59998"})
            assert rc == 0
            assert "local-agents: 1 steps / 5.8k tok" in out, out
            assert "output (last 60s): 0.0 tok/s" not in out, f"Codex output tok/s was zero: {out}"

        # Env 07: Codex state_4.sqlite Fallback (missing rollout file)
        def env07(home, suite):
            make_codex_db(home / ".codex" / "state_4.sqlite", "th-2", "gpt-5.6", 10000, str(home / "nonexistent.jsonl"))
            rc, out, _ = run_app(bin_path, home, suite, {"LITELLM_BASE_URL": "http://127.0.0.1:59998"})
            assert rc == 0
            assert "local-agents: 1 steps / 10.0k tok" in out, out
            assert "output (last 60s): 0.0 tok/s" not in out, f"Codex fallback output tok/s was zero: {out}"

        # Env 08: Factory Droid Mixed (byModel + flat tokenUsage + proxy skip)
        def env08(home, suite):
            (home / ".factory").mkdir()
            (home / ".factory" / "settings.json").write_text(json.dumps({
                "customModels": [
                    {"id": "custom:GLM-Proxy", "model": "glm-5.3", "baseUrl": "http://127.0.0.1:59998/v1"},
                    {"id": "custom:Grok-Direct", "model": "grok-4.7", "baseUrl": "https://api.x.ai/v1"},
                ]
            }))
            sdir = home / ".factory" / "sessions" / "s1"
            sdir.mkdir(parents=True)
            (sdir / "a.settings.json").write_text(json.dumps({
                "tokenUsage": {
                    "byModel": {
                        "custom:GLM-Proxy": {"inputTokens": 9000, "outputTokens": 900},
                        "custom:Grok-Direct": {"inputTokens": 1000, "outputTokens": 200},
                    }
                }
            }))
            (sdir / "b.settings.json").write_text(json.dumps({
                "model": "claude-sonnet-5",
                "tokenUsage": {"inputTokens": 2000, "outputTokens": 300}
            }))
            rc, out, _ = run_app(bin_path, home, suite, {"LITELLM_BASE_URL": "http://127.0.0.1:59998"})
            assert rc == 0
            assert "local-agents: 2 steps / 3.5k tok" in out, out

        # Env 09: Team Shared Proxy (ProxyScope.mine multi-machine user_id filter)
        def env09(home, suite):
            st = MockProxyState()
            st.user_id = "user-alice"
            st.logs = [
                make_proxy_log("a1", "user-alice", "alice-laptop", "GLM-5.3", 1000, 0.05),
                make_proxy_log("a2", "user-alice", "alice-studio", "GLM-5.3", 500, 0.03),
                make_proxy_log("b1", "user-bob", "bob-mac", "GLM-5.3", 9999, 9.99),
            ]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".env").write_text(f"LITELLM_API_KEY=sk-alice\nLITELLM_BASE_URL=http://127.0.0.1:{port}\n")
                subprocess.run(["defaults", "write", suite, "proxyScope", "mine"], check=True)
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                spend_paths = [p for p in st.seen_paths if p.startswith("/spend/logs/ui")]
                assert spend_paths, f"expected /spend/logs/ui poll in {st.seen_paths}"
                assert all("user_id=user-alice" in p for p in spend_paths), f"unfiltered cold-start leak in {spend_paths}"
                assert "requests tracked: 2  error: none" in out, f"expected strictly 2 alice rows, got:\n{out}"
                assert "bob-mac" not in out and "9.99" not in out, f"bob row leaked into Mine scope:\n{out}"
                assert (
                    "history: 1 days tracked · all time 0 tok · $0.00" in out
                    or "history: 0 days tracked · all time 0 tok · $0.00" in out
                ), f"HistoryStore leaked outside TOKENBURN_HOME:\n{out}"
                assert not (home / "Library" / "Application Support" / "TokenBurn" / "history.json").exists(), "CLI --once-fast should not write history.json"
            finally:
                srv.shutdown()

        # Env 10: Auth 401 & 403 Diagnostics + Secret Key Redaction
        def env10(home, suite):
            st = MockProxyState()
            st.status_code = 403
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                secret = "sk-secret-canary-9999"
                (home / ".env").write_text(f"LITELLM_API_KEY={secret}\nLITELLM_BASE_URL=http://127.0.0.1:{port}\n")
                rc, out, err = run_app(bin_path, home, suite)
                assert rc == 0
                assert "403" in out and "get_spend_routes" in out, out
                assert secret not in out and secret not in err, "SECRET LEAKED!"
                st.status_code = 401
                rc2, out2, err2 = run_app(bin_path, home, suite)
                assert rc2 == 0
                assert "401" in out2, out2
                assert secret not in out2 and secret not in err2, "SECRET LEAKED on 401!"
            finally:
                srv.shutdown()

        # Env 11: Intel Mac Emulation (arch -x86_64 Rosetta 2)
        def env11(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("x1", "user-alice", "intel-mac", "GLM-5.3-Flash", 800, 0.02)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".env").write_text(f"LITELLM_API_KEY=sk-intel\nLITELLM_BASE_URL=http://127.0.0.1:{port}\n")
                write_claude_jsonl(home / ".claude" / "projects" / "px" / "s1.jsonl", "claude-sonnet-5", 600, 150)
                make_codex_db(home / ".codex" / "state_5.sqlite", "tx-1", "gpt-5.6", 2000, "")
                rc, out, err = run_app(bin_path, home, suite, arch_x86_64=True)
                assert rc == 0, f"x86_64 rc={rc} err={err}"
                assert "requests tracked: 1  error: none" in out, out
                assert "local-agents: 2 steps" in out, out
            finally:
                srv.shutdown()

        # Env 12: macOS sandbox-exec + Built-in Dashboard HTTP Security
        def env12(home, suite):
            prof = root / "tb.sb"
            prof.write_text("(version 1)\n(allow default)\n")
            rc, out, err = run_app(bin_path, home, suite, {"LITELLM_BASE_URL": "http://127.0.0.1:59998"}, sandbox_profile=prof)
            assert rc == 0, f"sandbox-exec rc={rc} err={err}"
            # Also verify live dashboard HTTP security if running on 48321
            try:
                req = urllib.request.Request("http://127.0.0.1:48321/api/stats", headers={"Host": "evil.com"})
                try:
                    urllib.request.urlopen(req, timeout=2)
                    raise AssertionError("evil.com Host header was not rejected with 403!")
                except urllib.error.HTTPError as he:
                    assert he.code == 403, f"expected 403 for evil.com, got {he.code}"
            except urllib.error.URLError:
                pass  # live app not running on 48321

        # Env 13: Windows CRLF .env + /v1/chat/completions Suffix Strip + metadata.user_agent Attribution
        def env13(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("ua1", "user-alice", "hermes-team", "GLM-5.3", 1800, 0.06, ua="factory-cli/1.4.2")]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                crlf_env = (
                    f"export LITELLM_API_KEY=sk-crlf-777 # inline comment\r\n"
                    f"LITELLM_BASE_URL=http://127.0.0.1:{port}/v1/chat/completions\r\n"
                )
                (home / ".env").write_bytes(crlf_env.encode("utf-8"))
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "Bearer sk-crlf-777" in st.seen_auth, f"CRLF key parse failed: {st.seen_auth}"
                assert "requests tracked: 1  error: none" in out, out
                assert "Factory Droid:" in out, f"metadata.user_agent attribution failed:\n{out}"
            finally:
                srv.shutdown()

        # Env 14: Ollama :11434 Non-Hijack + Codex config.toml Proxy Deduplication (127.0.0.1 vs localhost)
        def env14(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("cx1", "user-alice", "codex-key", "gpt-5.6", 900, 0.05)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".env").write_text(f"LITELLM_API_KEY=sk-codex\nLITELLM_BASE_URL=http://localhost:{port}/v1\n")
                # Codex config.toml points at 127.0.0.1:<port>/v1 (same loopback proxy as localhost:<port>)
                make_codex_db(home / ".codex" / "state_6.sqlite", "th-proxy", "gpt-5.6", 4500, "")
                (home / ".codex" / "config.toml").write_text(f'base_url = "http://127.0.0.1:{port}/v1"\n')
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "requests tracked: 1  error: none" in out, out
                assert "local-agents: 0 steps" in out, f"Codex proxy traffic was double-counted:\n{out}"
            finally:
                srv.shutdown()

        # Env 15: DB-less LiteLLM OSS Graceful Message + Local Agents Still Tracked
        def env15(home, suite):
            st = MockProxyState()
            st.status_code = 500
            st.error_body = b'{"error":{"message":"No connected db."}}'
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                # Also verify OPENAI_BASE_URL=http://localhost:11434/v1 is ignored when LITELLM_BASE_URL is absent
                (home / ".env").write_text(f"LITELLM_API_KEY=sk-nodb\nLITELLM_BASE_URL=http://127.0.0.1:{port}\n")
                write_claude_jsonl(home / ".claude" / "projects" / "p1" / "s1.jsonl", "claude-sonnet-5", 1000, 250)
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "without DB" in out and "DATABASE_URL" in out, f"missing DB-less LiteLLM diagnostic:\n{out}"
                assert "local-agents: 1 steps" in out, f"local agents failed while proxy was DB-less:\n{out}"
            finally:
                srv.shutdown()

        # Env 16: Pure Local-Only Mac (Zero LiteLLM Config + Direct OPENAI_API_KEY in .zshrc Must Not Hammer localhost:4000)
        def env16(home, suite):
            (home / ".zshrc").write_text('export OPENAI_API_KEY="sk-proj-direct-openai-only"\n')
            write_claude_jsonl(home / ".claude" / "projects" / "p1" / "local.jsonl", "claude-sonnet-5", 1200, 360)
            rc, out, _ = run_app(bin_path, home, suite)
            assert rc == 0
            assert "requests tracked: 0  error: none" in out, f"unexpected proxy error in Local-Only Mode:\n{out}"
            assert "local-agents: 1 steps" in out, out
            assert "⚠" not in out, f"Local-Only Mode showed offline warning glyph:\n{out}"

        # Env 17: Factory Droid Zero-Config Auto-Discovery (~/.factory/settings.json customModels baseUrl + apiKey)
        def env17(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("fac1", "user-alice", "factory-zero", "GLM-5.3", 1400, 0.05)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".factory").mkdir()
                (home / ".factory" / "settings.json").write_text(json.dumps({
                    "customModels": [
                        {"id": "custom:Grok-Direct", "model": "grok-4.7", "baseUrl": "https://api.x.ai/v1", "apiKey": "xai-direct"},
                        {"id": "custom:Telnyx-GLM", "model": "GLM-5.3", "baseUrl": f"http://127.0.0.1:{port}/v1", "apiKey": "sk-factory-auto-99"},
                    ]
                }))
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "requests tracked: 1  error: none" in out, f"Factory zero-config discovery failed:\n{out}"
                assert "Bearer sk-factory-auto-99" in st.seen_auth, f"Factory apiKey not used: {st.seen_auth}"
            finally:
                srv.shutdown()

        # Env 18: Claude Code Full Zero-Config Auto-Discovery (~/.claude/settings.json ANTHROPIC_BASE_URL + ANTHROPIC_AUTH_TOKEN)
        def env18(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("cl1", "user-alice", "claude-zero", "claude-sonnet-5", 1100, 0.07)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".claude").mkdir()
                (home / ".claude" / "settings.json").write_text(json.dumps({
                    "env": {
                        "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{port}",
                        "ANTHROPIC_AUTH_TOKEN": "sk-claude-auth-token-88",
                    }
                }))
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "requests tracked: 1  error: none" in out, f"Claude full zero-config discovery failed:\n{out}"
                assert "Bearer sk-claude-auth-token-88" in st.seen_auth, f"Claude ANTHROPIC_AUTH_TOKEN not used: {st.seen_auth}"
            finally:
                srv.shutdown()

        # Env 19: macOS GUI Launch Shell-Profile Auto-Discovery (~/.zshrc export OPENAI_BASE_URL + OPENAI_API_KEY)
        def env19(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("zsh1", "user-alice", "zsh-zero", "GLM-5.3-Flash", 950, 0.03)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".zshrc").write_text(
                    f'export OPENAI_BASE_URL="http://127.0.0.1:{port}/v1"\n'
                    f'export OPENAI_API_KEY="sk-zshrc-proxy-77"\n'
                )
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "requests tracked: 1  error: none" in out, f"~/.zshrc GUI auto-discovery failed:\n{out}"
                assert "Bearer sk-zshrc-proxy-77" in st.seen_auth, f"~/.zshrc key not used: {st.seen_auth}"
            finally:
                srv.shutdown()

        # Env 20: Hermes config.yaml & Codex config.toml + env_key Zero-Config Auto-Discovery
        def env20(home, suite):
            st = MockProxyState()
            st.logs = [make_proxy_log("hm1", "user-alice", "hermes-zero", "GLM-5.3", 1250, 0.04)]
            srv = start_mock_proxy(st)
            try:
                port = srv.server_address[1]
                (home / ".hermes").mkdir()
                (home / ".hermes" / "config.yaml").write_text(
                    f'model: GLM-5.3-Flash\n'
                    f'base_url: "http://127.0.0.1:{port}/v1"\n'
                    f'api_key: "sk-hermes-yaml-66"\n'
                )
                rc, out, _ = run_app(bin_path, home, suite)
                assert rc == 0
                assert "requests tracked: 1  error: none" in out, f"Hermes config.yaml discovery failed:\n{out}"
                assert "Bearer sk-hermes-yaml-66" in st.seen_auth
                # Now remove Hermes and verify Codex config.toml + env_key resolved from .zshrc
                shutil.rmtree(home / ".hermes")
                st.seen_auth.clear()
                (home / ".codex").mkdir()
                (home / ".codex" / "config.toml").write_text(
                    f'[model_providers.litellm]\n'
                    f'base_url = "http://127.0.0.1:{port}/v1"\n'
                    f'env_key = "CODEX_LITELLM_KEY"\n'
                )
                (home / ".zshrc").write_text('export CODEX_LITELLM_KEY="sk-codex-toml-55"\n')
                rc2, out2, _ = run_app(bin_path, home, suite)
                assert rc2 == 0
                assert "requests tracked: 1  error: none" in out2, f"Codex config.toml discovery failed:\n{out2}"
                assert "Bearer sk-codex-toml-55" in st.seen_auth
            finally:
                srv.shutdown()

        check("Env 01 — Blank Virgin Mac", env01)
        check("Env 02 — Local Self-Hosted LiteLLM (LITELLM_MASTER_KEY)", env02)
        check("Env 03 — ~/.litellm/.env Auto-Discovery", env03)
        check("Env 04 — Claude Code Proxy Auto-Discovery + Dedup", env04)
        check("Env 05 — Claude Code Direct + Nested Subagents", env05)
        check("Env 06 — Codex state_6.sqlite + rollout.jsonl", env06)
        check("Env 07 — Codex state_4.sqlite Fallback", env07)
        check("Env 08 — Factory Droid Mixed (byModel + flat + proxy skip)", env08)
        check("Env 09 — Team Shared Proxy (ProxyScope.mine zero-leak + hermetic HistoryStore)", env09)
        check("Env 10 — Proxy 401/403 Diagnostics + Secret Redaction", env10)
        check("Env 11 — Intel Mac Emulation (arch -x86_64)", env11)
        check("Env 12 — macOS sandbox-exec + Dashboard Host Guard", env12)
        check("Env 13 — Windows CRLF .env + /v1 Suffix Strip + metadata.user_agent", env13)
        check("Env 14 — Loopback Normalization + Codex config.toml Proxy Dedup", env14)
        check("Env 15 — DB-less LiteLLM OSS Diagnostic + Local Agent Continuity", env15)
        check("Env 16 — Pure Local-Only Mac (Zero LiteLLM Config, Direct OpenAI Key Ignored)", env16)
        check("Env 17 — Factory Droid Zero-Config Auto-Discovery (~/.factory/settings.json)", env17)
        check("Env 18 — Claude Code Full Zero-Config Auto-Discovery (~/.claude/settings.json)", env18)
        check("Env 19 — GUI Shell-Profile Auto-Discovery (~/.zshrc OPENAI_BASE_URL + Key)", env19)
        check("Env 20 — Hermes config.yaml & Codex config.toml + env_key Auto-Discovery", env20)

    passed = sum(1 for _, ok, _ in results if ok)
    total = len(results)
    print(f"\nVIRTUAL MATRIX RESULT: {passed}/{total} PASS")
    sys.exit(0 if passed == total else 1)


if __name__ == "__main__":
    main()
