#!/bin/sh
# Groq provider test with a fake Groq server. No key, no network.
# Asserts: /models sends the bearer key and a non-default User-Agent
# (Cloudflare answers the python-urllib agent with 403/1010), chat models
# list without the OpenRouter free filter (whisper/tts/orpheus/guard rows
# dropped), cache lands in the per-provider file, and the chat request
# carries no OpenRouter-only reasoning field. Clipboard stubbed to a file.
set -eu
cd "$(dirname "$0")/.."

PORT=18821
T=$(mktemp -d)
trap 'kill $SRV 2>/dev/null || true; rm -rf "$T"' EXIT INT TERM

mkdir -p "$T/bin" "$T/home"
cat > "$T/bin/wl-copy" <<'EOF'
#!/bin/sh
cat > "$CLIP_BUF"
EOF
chmod +x "$T/bin/wl-copy"
export CLIP_BUF="$T/clip.txt"

python3 - "$PORT" "$T/req.log" "$T/get.log" <<'PY' &
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys

PORT, LOG, GETLOG = int(sys.argv[1]), sys.argv[2], sys.argv[3]

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        with open(GETLOG, "a") as f:
            f.write(self.headers.get("Authorization", "") + "|"
                    + self.headers.get("User-Agent", "") + "\n")
        raw = json.dumps({"data": [
            {"id": "llama-3.3-70b-versatile", "object": "model",
             "context_window": 131072, "active": True},
            {"id": "openai/gpt-oss-20b", "object": "model",
             "context_window": 131072, "active": True},
            {"id": "whisper-large-v3", "object": "model", "active": True},
            {"id": "playai-tts", "object": "model", "active": True},
            {"id": "canopylabs/orpheus-v1-english", "object": "model",
             "context_window": 4000, "active": True},
            {"id": "meta-llama/llama-prompt-guard-2-86m", "object": "model",
             "context_window": 512, "active": True},
            {"id": "openai/gpt-oss-safeguard-20b", "object": "model",
             "context_window": 131072, "active": True},
            {"id": "allam-2-7b", "object": "model",
             "context_window": 4096, "active": True},
        ]}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers(); self.wfile.write(raw)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(n) or b"{}")
        with open(LOG, "a") as f:
            f.write(json.dumps({"auth": self.headers.get("Authorization", ""),
                                "ua": self.headers.get("User-Agent", ""),
                                "body": body}) + "\n")
        raw = json.dumps({"choices": [{"message": {"content": "Hello world"}}]}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers(); self.wfile.write(raw)

    def log_message(self, *a):
        pass

HTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY
SRV=$!
sleep 0.5

cat > "$T/cfg.toml" <<EOF
provider = "groq"
groq_api_key = "groq-test-key"
model = "llama-3.3-70b-versatile"
timeout_secs = 10
base_url = "http://127.0.0.1:$PORT"
EOF

fail() { echo "FAIL: $1" >&2; exit 1; }

# 1. --list-models: groq chat models, no pricing needed, whisper/tts out
ROWS=$(HOME="$T/home" HT_CONFIG="$T/cfg.toml" ./hotkey-translation --list-models)
echo "$ROWS" | grep -q "llama-3.3-70b-versatile" || fail "groq model missing: $ROWS"
echo "$ROWS" | grep -q "gpt-oss-20b" || fail "second groq model missing: $ROWS"
echo "$ROWS" | grep -q "whisper" && fail "whisper leaked into the groq list"
echo "$ROWS" | grep -q "tts" && fail "tts leaked into the groq list"
echo "$ROWS" | grep -q "orpheus" && fail "orpheus TTS leaked into the groq list"
echo "$ROWS" | grep -q "prompt-guard" && fail "prompt-guard leaked into the groq list"
echo "$ROWS" | grep -q "safeguard" && fail "safeguard leaked into the groq list"
[ -s "$T/home/.cache/hotkey-translation/models_groq.json" ] \
  || fail "groq cache file not written"
[ ! -e "$T/home/.cache/hotkey-translation/models.json" ] \
  || fail "groq fetch polluted the openrouter cache"
grep -q "Bearer groq-test-key" "$T/get.log" || fail "/models sent no groq bearer key"
grep -q "hotkey-translation/" "$T/get.log" || fail "/models sent no identifying User-Agent"

# 2. translate: bearer key, model, and no OpenRouter reasoning field
: > "$T/req.log"
PATH="$T/bin:$PATH" HOME="$T/home" HT_CONFIG="$T/cfg.toml" \
  HT_TEXT="你好世界" ./hotkey-translation > "$T/out.txt"
[ "$(cat "$T/out.txt")" = "Hello world" ] || fail "output: $(cat "$T/out.txt")"
[ "$(cat "$CLIP_BUF")" = "Hello world" ] || fail "clipboard stub: $(cat "$CLIP_BUF")"
python3 - "$T/req.log" <<'PY' || fail "groq chat request wrong"
import json, sys
req = json.loads(open(sys.argv[1]).readlines()[-1])
assert req["auth"] == "Bearer groq-test-key", req["auth"]
assert req["ua"].startswith("hotkey-translation/"), req["ua"]
body = req["body"]
assert body["model"] == "llama-3.3-70b-versatile", body
assert "reasoning" not in body, body
assert body["messages"][-1]["content"] == "你好世界", body
PY

# 3. pure provider resolution: stale other-provider base_url yields
python3 - <<'PY' || fail "provider resolution wrong"
from importlib.machinery import SourceFileLoader
m = SourceFileLoader('ht', 'hotkey-translation').load_module()
assert m.resolve_provider({"provider": "groq"}, "") == "groq"
assert m.resolve_provider({"base_url": "https://api.groq.com/openai/v1"},
                          "https://api.groq.com/openai/v1") == "groq"
assert m.resolve_base_url({"base_url": "https://openrouter.ai/api/v1"},
                          "groq") == "https://api.groq.com/openai/v1"
assert m.resolve_base_url({}, "openrouter") == "https://openrouter.ai/api/v1"
rows = [{"id": "llama-3.1-8b-instant", "context_window": 131072}]
assert m.filter_models(rows, "groq")[0]["ctx"] == "131K"
assert m.filter_models(rows, "openrouter") == []
for bad in ("canopylabs/orpheus-v1-english", "meta-llama/llama-prompt-guard-2-86m",
            "openai/gpt-oss-safeguard-20b"):
    assert m.filter_models([{"id": bad, "context_window": 131072}], "groq") == [], bad
# Default fallback: preferred general chat model beats alphabetical niche
# models; without a preferred one, the largest context wins.
models = [{"id": "allam-2-7b", "name": "allam-2-7b", "ctx": "4K"},
          {"id": "openai/gpt-oss-20b", "name": "openai/gpt-oss-20b", "ctx": "131K"}]
assert m.pick_default_model(models, "groq") == "openai/gpt-oss-20b"
models = [{"id": "allam-2-7b", "name": "allam-2-7b", "ctx": "4K"},
          {"id": "qwen/qwen3.8-27b", "name": "qwen/qwen3.8-27b", "ctx": "131K"}]
assert m.pick_default_model(models, "groq") == "qwen/qwen3.8-27b"
assert m.pick_default_model(models, "openrouter") == "allam-2-7b"
PY

echo "PASS: groq provider lists chat models with auth and UA, translates without reasoning field"
