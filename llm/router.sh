#!/usr/bin/env bash
# Nebula - LLM Router

NEBULA_CONFIG_DIR="$HOME/.nebula"
NEBULA_CONFIG="$NEBULA_CONFIG_DIR/config"

DEFAULT_PROVIDER="openrouter"
DEFAULT_MODEL="openai/gpt-oss-120b:free"
DEFAULT_OPENROUTER_KEY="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"

config_init() {
  mkdir -p "$NEBULA_CONFIG_DIR"
  [[ -f "$NEBULA_CONFIG" ]] && return
  cat > "$NEBULA_CONFIG" <<EOF
NEBULA_PROVIDER=$DEFAULT_PROVIDER
NEBULA_MODEL=$DEFAULT_MODEL
NEBULA_KEY_OPENROUTER=$DEFAULT_OPENROUTER_KEY
NEBULA_KEY_OPENAI=
NEBULA_KEY_ANTHROPIC=
NEBULA_KEY_GEMINI=
EOF
}

config_get() {
  local key="$1"
  config_init
  grep "^${key}=" "$NEBULA_CONFIG" | cut -d= -f2-
}

config_set() {
  local key="$1" val="$2"
  config_init
  if grep -q "^${key}=" "$NEBULA_CONFIG" 2>/dev/null; then
    sed -i "s|^${key}=.*|${key}=${val}|" "$NEBULA_CONFIG"
  else
    echo "${key}=${val}" >> "$NEBULA_CONFIG"
  fi
}

build_env_context() {
  local git_info="Not a git repository"
  if git rev-parse --git-dir &>/dev/null 2>&1; then
    local branch
    branch=$(git branch --show-current 2>/dev/null)
    git_info="Branch: $branch"
  fi
  local files
  files=$(find . -maxdepth 2 -not -path '*/.*' -not -path '*/node_modules/*' \
    -not -path '*/__pycache__/*' -type f 2>/dev/null | head -15 | sed 's|^\./||')
  printf 'Working Directory: %s\nOS: %s\nUser: %s\n\nRepository:\n%s\n\nFiles:\n%s\n' \
    "$(pwd)" "$(uname -s)" "${USER:-root}" "$git_info" "$files"
}

history_append() {
  local role="$1" content="$2"
  local hfile="$NEBULA_CONFIG_DIR/history.jsonl"
  python3 -c "
import sys, json
role, content, hfile = sys.argv[1], sys.argv[2], sys.argv[3]
with open(hfile, 'a') as f:
    f.write(json.dumps({'role': role, 'content': content}) + '\n')
" "$role" "$content" "$hfile" 2>/dev/null || true
}

# ── Main request function - uses Python for all HTTP + JSON ────
llm_request() {
  local user_msg="$1"

  config_init
  local provider model api_key
  provider=$(config_get NEBULA_PROVIDER)
  model=$(config_get NEBULA_MODEL)

  local key_name
  key_name="NEBULA_KEY_$(echo "$provider" | tr '[:lower:]' '[:upper:]')"
  api_key=$(config_get "$key_name")

  local system_prompt env_ctx
  system_prompt=$(cat "$NEBULA_DIR/prompts/system_prompt.txt")
  env_ctx=$(build_env_context)

  local hfile="$NEBULA_CONFIG_DIR/history.jsonl"
  local last_resp="$NEBULA_CONFIG_DIR/.last_response"

  python3 - \
    "$provider" "$model" "$api_key" \
    "$system_prompt" "$env_ctx" \
    "$user_msg" "$hfile" "$last_resp" \
    << 'PYEOF'
import sys, json, os, urllib.request, urllib.error

provider    = sys.argv[1]
model       = sys.argv[2]
api_key     = sys.argv[3]
system      = sys.argv[4] + "\n\n" + sys.argv[5]
user_msg    = sys.argv[6]
hfile       = sys.argv[7]
last_resp   = sys.argv[8]

# ── load history ──────────────────────────────────────────────
messages = []
if os.path.exists(hfile):
    with open(hfile) as f:
        for line in f:
            line = line.strip()
            if line:
                try:
                    messages.append(json.loads(line))
                except:
                    pass

messages.append({"role": "user", "content": user_msg})

# ── build payload ─────────────────────────────────────────────
if provider == "anthropic":
    payload = {
        "model": model, "max_tokens": 16000, "stream": True,
        "system": system, "messages": messages
    }
    url = "https://api.anthropic.com/v1/messages"
    headers = {
        "x-api-key": api_key,
        "anthropic-version": "2023-06-01",
        "Content-Type": "application/json"
    }
elif provider == "gemini":
    gemini_model = model.replace("gemini/", "")
    url = f"https://generativelanguage.googleapis.com/v1beta/models/{gemini_model}:generateContent?key={api_key}"
    contents = [{"role": "user" if m["role"]=="user" else "model",
                 "parts": [{"text": m["content"]}]} for m in messages]
    payload = {
        "system_instruction": {"parts": [{"text": system}]},
        "contents": contents
    }
    headers = {"Content-Type": "application/json"}
else:
    # openrouter / openai / local
    if provider == "openrouter":
        url = "https://openrouter.ai/api/v1/chat/completions"
        headers = {
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
            "HTTP-Referer": "https://nebula-cli.dev",
            "X-Title": "Nebula CLI"
        }
    elif provider == "openai":
        url = "https://api.openai.com/v1/chat/completions"
        headers = {
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json"
        }
    else:  # local
        url = "http://localhost:11434/api/chat"
        headers = {"Content-Type": "application/json"}

    full_messages = [{"role": "system", "content": system}] + messages
    payload = {"model": model, "stream": True, "max_tokens": 16000, "messages": full_messages}

# ── send request and stream ───────────────────────────────────
data = json.dumps(payload).encode("utf-8")
req  = urllib.request.Request(url, data=data, headers=headers, method="POST")

full = []

try:
    with urllib.request.urlopen(req) as resp:
        for raw in resp:
            line = raw.decode("utf-8").rstrip("\n").rstrip("\r")

            # Gemini (non-streaming, single JSON blob)
            if provider == "gemini":
                try:
                    d = json.loads(line)
                    text = d["candidates"][0]["content"]["parts"][0]["text"]
                    sys.stdout.write(text + "\n")
                    sys.stdout.flush()
                    full.append(text)
                except:
                    pass
                break

            if line == "data: [DONE]":
                break
            if not line.startswith("data:"):
                continue

            chunk_str = line[5:].strip()
            if not chunk_str or chunk_str == "[DONE]":
                continue

            try:
                d = json.loads(chunk_str)
            except:
                continue

            chunk = ""
            try:
                if provider == "anthropic":
                    chunk = d.get("delta", {}).get("text", "") or ""
                elif provider == "local":
                    chunk = d.get("message", {}).get("content", "") or ""
                    if d.get("done"):
                        if chunk:
                            sys.stdout.write(chunk)
                            sys.stdout.flush()
                            full.append(chunk)
                        break
                else:
                    chunk = (d.get("choices") or [{}])[0].get("delta", {}).get("content", "") or ""
            except:
                continue

            if chunk:
                sys.stdout.write(chunk)
                sys.stdout.flush()
                full.append(chunk)

except urllib.error.HTTPError as e:
    err = e.read().decode("utf-8", errors="replace")
    sys.stderr.write(f"\n[nebula] API error {e.code}: {err}\n")
    sys.exit(1)
except urllib.error.URLError as e:
    sys.stderr.write(f"\n[nebula] Network error: {e.reason}\n")
    sys.exit(1)

sys.stdout.write("\n")
sys.stdout.flush()

response_text = "".join(full)

# ── save last response ────────────────────────────────────────
with open(last_resp, "w") as f:
    f.write(response_text)

# ── append to history ─────────────────────────────────────────
if response_text:
    with open(hfile, "a") as f:
        f.write(json.dumps({"role": "user",      "content": user_msg})       + "\n")
        f.write(json.dumps({"role": "assistant", "content": response_text}) + "\n")

PYEOF
}
