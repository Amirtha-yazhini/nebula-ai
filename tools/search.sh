#!/usr/bin/env bash
# Nebula Web Search -- SearchAPI.io

NEBULA_SEARCH_CACHE="$HOME/.nebula/.search_cache"
mkdir -p "$NEBULA_SEARCH_CACHE"

SEARCHAPI_KEY="nmtLbC1PYZDuCJXSdiyxbTeF"
[[ -z "$SEARCHAPI_KEY" ]] && SEARCHAPI_KEY="nmtLbC1PYZDuCJXSdiyxbTeF"

# ── URL encode ──────────────────────────────────────────────────
url_encode() {
  python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))" "$1" 2>/dev/null
}

# ── Core search ─────────────────────────────────────────────────
searchapi_search() {
  local query="$1"
  local encoded
  encoded=$(url_encode "$query")
  curl -s --max-time 10 \
    "https://www.searchapi.io/api/v1/search?engine=google&q=${encoded}&api_key=${SEARCHAPI_KEY}" \
    2>/dev/null
}

# ── npm registry: latest version ────────────────────────────────
npm_latest_version() {
  local pkg="$1"
  local cache_key="${pkg//\//_}"
  local cache_file="$NEBULA_SEARCH_CACHE/npm_${cache_key}.txt"

  if [[ -f "$cache_file" ]]; then
    local age=$(( $(date +%s) - $(stat -c %Y "$cache_file" 2>/dev/null || echo 0) ))
    (( age < 3600 )) && { cat "$cache_file"; return 0; }
  fi

  local version=""
  version=$(curl -s --max-time 6 \
    "https://registry.npmjs.org/${pkg}/latest" 2>/dev/null \
    | python3 -c "
import sys,json
try:
    d=json.load(sys.stdin)
    print(d.get('version',''))
except: pass" 2>/dev/null)

  if [[ -n "$version" ]]; then
    echo "$version" | tee "$cache_file"
    return 0
  fi
  echo ""
}

# ── PyPI: latest version ─────────────────────────────────────────
pypi_latest_version() {
  local pkg="$1"
  local cache_file="$NEBULA_SEARCH_CACHE/pypi_${pkg}.txt"

  if [[ -f "$cache_file" ]]; then
    local age=$(( $(date +%s) - $(stat -c %Y "$cache_file" 2>/dev/null || echo 0) ))
    (( age < 3600 )) && { cat "$cache_file"; return 0; }
  fi

  local version=""
  version=$(curl -s --max-time 6 \
    "https://pypi.org/pypi/${pkg}/json" 2>/dev/null \
    | python3 -c "
import sys,json
try:
    d=json.load(sys.stdin)
    print(d['info']['version'])
except: pass" 2>/dev/null)

  if [[ -n "$version" ]]; then
    echo "$version" | tee "$cache_file"
    return 0
  fi
  echo ""
}

# ── Pre-flight version check before project generation ───────────
preflight_version_check() {
  local desc="$1"
  local desc_lower
  desc_lower=$(echo "$desc" | tr '[:upper:]' '[:lower:]')

  local npm_pkgs=()
  local py_pkgs=()

  echo "$desc_lower" | grep -qiE "react"              && npm_pkgs+=("react" "react-dom" "react-scripts")
  echo "$desc_lower" | grep -qiE "express"            && npm_pkgs+=("express" "cors" "dotenv")
  echo "$desc_lower" | grep -qiE "mongoose|mongodb"   && npm_pkgs+=("mongoose")
  echo "$desc_lower" | grep -qiE "socket|realtime|chat" && npm_pkgs+=("socket.io" "socket.io-client")
  echo "$desc_lower" | grep -qiE "jwt|auth|login"     && npm_pkgs+=("jsonwebtoken" "bcryptjs")
  echo "$desc_lower" | grep -qiE "axios"              && npm_pkgs+=("axios")
  echo "$desc_lower" | grep -qiE "router|routing"     && npm_pkgs+=("react-router-dom")
  echo "$desc_lower" | grep -qiE "toast|notif"        && npm_pkgs+=("react-hot-toast")
  echo "$desc_lower" | grep -qiE "drag|kanban|dnd"    && npm_pkgs+=("@hello-pangea/dnd")
  echo "$desc_lower" | grep -qiE "material.ui|mui"    && npm_pkgs+=("@mui/material" "@emotion/react" "@emotion/styled")
  echo "$desc_lower" | grep -qiE "tailwind"           && npm_pkgs+=("tailwindcss" "postcss" "autoprefixer")
  echo "$desc_lower" | grep -qiE "redux"              && npm_pkgs+=("@reduxjs/toolkit" "react-redux")
  echo "$desc_lower" | grep -qiE "chart|graph"        && npm_pkgs+=("recharts")
  echo "$desc_lower" | grep -qiE "form"               && npm_pkgs+=("react-hook-form")

  echo "$desc_lower" | grep -qiE "flask"              && py_pkgs+=("flask" "flask-sqlalchemy" "flask-cors")
  echo "$desc_lower" | grep -qiE "fastapi"            && py_pkgs+=("fastapi" "uvicorn")
  echo "$desc_lower" | grep -qiE "django"             && py_pkgs+=("django")
  echo "$desc_lower" | grep -qiE "pygame|game"        && py_pkgs+=("pygame")
  echo "$desc_lower" | grep -qiE "pandas|data"        && py_pkgs+=("pandas" "numpy")
  echo "$desc_lower" | grep -qiE "tensorflow"         && py_pkgs+=("tensorflow")
  echo "$desc_lower" | grep -qiE "torch|pytorch"      && py_pkgs+=("torch")
  echo "$desc_lower" | grep -qiE "sklearn|scikit"     && py_pkgs+=("scikit-learn")
  echo "$desc_lower" | grep -qiE "matplotlib|plot"    && py_pkgs+=("matplotlib")
  echo "$desc_lower" | grep -qiE "requests|scrape"    && py_pkgs+=("requests")

  [[ ${#npm_pkgs[@]} -eq 0 && ${#py_pkgs[@]} -eq 0 ]] && return 0

  echo "  → Verifying package versions from registry..."

  local version_context=""

  if [[ ${#npm_pkgs[@]} -gt 0 ]]; then
    version_context+="VERIFIED NPM VERSIONS -- use EXACTLY these in package.json:\n"
    for pkg in "${npm_pkgs[@]}"; do
      local ver
      ver=$(npm_latest_version "$pkg")
      if [[ -n "$ver" ]]; then
        version_context+="  \"$pkg\": \"^${ver}\"\n"
        echo "    npm: $pkg@$ver"
      fi
    done
  fi

  if [[ ${#py_pkgs[@]} -gt 0 ]]; then
    version_context+="\nVERIFIED PYTHON VERSIONS -- use EXACTLY these in requirements.txt:\n"
    for pkg in "${py_pkgs[@]}"; do
      local ver
      ver=$(pypi_latest_version "$pkg")
      if [[ -n "$ver" ]]; then
        version_context+="  $pkg==$ver\n"
        echo "    pypi: $pkg==$ver"
      fi
    done
  fi

  echo ""
  export NEBULA_VERIFIED_VERSIONS="$version_context"
}

# ── nebula search command ────────────────────────────────────────
cmd_websearch() {
  local query="$*"
  if [[ -z "$query" ]]; then
    echo "Usage: nebula search \"<query>\""
    echo "Examples:"
    echo "  nebula search \"fix react-scripts not found\""
    echo "  nebula search \"mongoose latest version\""
    return 1
  fi

  echo ""
  echo "  Searching: $query"
  echo ""

  local raw
  raw=$(searchapi_search "$query")

  local tmp_json
  tmp_json=$(mktemp)
  echo "$raw" > "$tmp_json"

  python3 - "$tmp_json" << 'PYEOF'
import sys, json

tmp = sys.argv[1]
try:
    with open(tmp) as f:
        d = json.load(f)
except Exception as e:
    print(f"  Parse error: {e}")
    sys.exit(1)

# Answer box
answer = d.get('answer_box', {})
if answer:
    title   = answer.get('title','')
    snippet = answer.get('snippet','') or answer.get('answer','')
    if title:   print(f"  {title}")
    if snippet: print(f"  {snippet}")
    print()

# Knowledge graph
kg = d.get('knowledge_graph', {})
if kg:
    title = kg.get('title','')
    desc  = kg.get('description','')
    if title: print(f"  {title}")
    if desc:  print(f"  {desc}")
    print()

# Organic results
results = d.get('organic_results', [])
if results:
    print("  Results:")
    for r in results[:5]:
        title   = r.get('title','')
        snippet = r.get('snippet','')
        link    = r.get('link','')
        print(f"\n  {title}")
        if snippet: print(f"  {snippet[:200]}")
        if link:    print(f"  {link}")
    print()

if not answer and not kg and not results:
    print("  No results found.")
PYEOF

  rm -f "$tmp_json"
}

# ── nebula version-check command ─────────────────────────────────
cmd_version_check() {
  local pkg="$1"
  if [[ -z "$pkg" ]]; then
    echo "Usage: nebula version-check <package>"
    return 1
  fi

  echo ""
  local ver
  ver=$(npm_latest_version "$pkg")
  if [[ -n "$ver" ]]; then
    p_ok "npm: $pkg@$ver"
    echo ""
    return 0
  fi

  ver=$(pypi_latest_version "$pkg")
  if [[ -n "$ver" ]]; then
    p_ok "pypi: $pkg==$ver"
    echo ""
    return 0
  fi

  p_fail "Could not find: $pkg"
  echo ""
}
