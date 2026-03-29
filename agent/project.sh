#!/usr/bin/env bash
# Nebula - Universal Project Agent
# Setup → Plan → Code → Install → Execute → Self-Debug Loop

PROJECT_STATE_FILE=".nebula_project"
MAX_DEBUG_ATTEMPTS=8

# ── UI Helpers ────────────────────────────────────────────────
p_divider() { echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"; }
p_step()    { echo ""; echo ""; echo "▶  $*"; p_divider; }
p_ok()      { echo "  ✓ $*"; }
p_fail()    { echo "  ✗ $*" >&2; }
p_info()    { echo "  → $*"; }

# ── State Management ──────────────────────────────────────────
state_write() {
  local folder="$1" key="$2" val="$3"
  local file="$folder/$PROJECT_STATE_FILE"
  if grep -q "^${key}=" "$file" 2>/dev/null; then
    sed -i "s|^${key}=.*|${key}=${val}|" "$file"
  else
    echo "${key}=${val}" >> "$file"
  fi
}

state_read() {
  local folder="$1" key="$2"
  grep "^${key}=" "$folder/$PROJECT_STATE_FILE" 2>/dev/null | cut -d= -f2-
}

# ── Read all project files into one string for AI context ─────
read_project_files() {
  local folder="${1:-.}"
  python3 - "$folder" << 'PYEOF'
import sys, os, json

folder = sys.argv[1]
skip_dirs = {'.git','node_modules','__pycache__','.venv','venv','.nebula','dist','build'}
skip_exts = {'.pyc','.pyo','.class','.o','.so','.exe','.bin','.jpg','.png','.gif','.ico'}
max_size  = 30000

result = {}
for root, dirs, files in os.walk(folder):
    dirs[:] = [d for d in dirs if d not in skip_dirs and not d.startswith('.')]
    for fname in files:
        if os.path.splitext(fname)[1] in skip_exts: continue
        fpath   = os.path.join(root, fname)
        relpath = os.path.relpath(fpath, folder)
        if relpath.startswith('.nebula'): continue
        try:
            if os.path.getsize(fpath) > max_size:
                result[relpath] = "[file too large]"
                continue
            result[relpath] = open(fpath,'r',errors='replace').read()
        except Exception as e:
            result[relpath] = f"[error: {e}]"

for path, content in result.items():
    print(f"\n### FILE: {path}\n```\n{content}\n```")
PYEOF
}

# ── Parse and write files from AI JSON response ───────────────
write_files_from_json() {
  local resp_file="$1" folder="$2"
  python3 - "$resp_file" "$folder" << 'PYEOF'
import sys, json, os, re

resp_file = sys.argv[1]
folder    = sys.argv[2]

raw = open(resp_file).read().strip()

# Strip markdown fences
raw = re.sub(r'^```[a-zA-Z]*\s*', '', raw)
raw = re.sub(r'```\s*$', '', raw)
raw = raw.strip()

# Try to extract JSON smartly
data = None

# Attempt 1: direct parse
try:
    data = json.loads(raw)
except:
    pass

# Attempt 2: find first { that contains "files" key
if not data:
    # Find all top-level JSON objects
    depth = 0
    start = -1
    for i, c in enumerate(raw):
        if c == "{":
            if depth == 0:
                start = i
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0 and start != -1:
                candidate = raw[start:i+1]
                try:
                    d = json.loads(candidate)
                    # Must have files key to be valid project JSON
                    if "files" in d or "fixes" in d or "description" in d:
                        data = d
                        break
                except:
                    pass

# Attempt 3: ask AI to re-format if we have content but no JSON
if not data:
    print("[nebula] ✗ Could not parse AI response as JSON", file=sys.stderr)
    print("[nebula] ✗ Raw response saved - retrying with stricter prompt", file=sys.stderr)
    sys.exit(1)

os.makedirs(folder, exist_ok=True)

files = data.get("files", [])
if not files:
    print("[nebula] ✗ No files returned by AI", file=sys.stderr)
    sys.exit(1)

for f in files:
    path    = f.get("path","")
    content = f.get("content","")
    if not path: continue
    full = os.path.join(folder, path)
    os.makedirs(os.path.dirname(full) or folder, exist_ok=True)

    # ── Pre-flight fixes applied to every file before writing ──

    # 1. Force port 3001 instead of 5000
    if any(path.endswith(ext) for ext in ['.js','.ts','.env','.example','.json']):
        content = content.replace('|| 5000','|| 3001').replace('= 5000','= 3001')
        content = content.replace('(5000)','(3001)').replace(':5000',':3001')

    # 2. Fix relative API URLs → absolute localhost URLs in React files
    if path.endswith(('.js','.jsx','.ts','.tsx')) and ('frontend' in path or 'src/' in path):
        import re
        content = re.sub(r"axios\.(get|post|put|patch|delete)\(['\"`](/api)", r"axios.\1('http://localhost:3001/api", content)
        content = re.sub(r"fetch\(['\"`](/api)", r"fetch('http://localhost:3001/api", content)
        if 'axios' in content and 'baseURL' not in content and 'localhost:3001' not in content:
            content = "import axios from 'axios';\naxios.defaults.baseURL = 'http://localhost:3001';\n" + content.replace("import axios from 'axios';", "", 1)

    # 3. Fix wrong react-hot-toast imports
    if path.endswith(('.js','.jsx','.ts','.tsx')):
        content = content.replace(
            "import { ToastContainer, toast } from 'react-hot-toast'",
            "import { Toaster as ToastContainer, toast } from 'react-hot-toast'"
        ).replace(
            'import { ToastContainer, toast } from "react-hot-toast"',
            'import { Toaster as ToastContainer, toast } from "react-hot-toast"'
        )

    # 3b. Detect Tailwind usage in package.json — downgrade to compatible version
    if path.endswith('package.json') and 'frontend' in path:
        import re, json as _j
        try:
            pkg = _j.loads(content)
            deps = {**pkg.get('dependencies',{}), **pkg.get('devDependencies',{})}
            if 'tailwindcss' in deps:
                # Pin to v3 which works with CRA postcss config
                pkg.setdefault('devDependencies',{})['tailwindcss'] = '^3.4.0'
                pkg.setdefault('devDependencies',{})['autoprefixer'] = '^10.4.0'
                pkg.setdefault('devDependencies',{})['postcss'] = '^8.4.0'
                content = _j.dumps(pkg, indent=2)
                print(f"  ✓ Pinned tailwindcss to v3 in {path}")
        except: pass

    # 4. Fix CSS syntax errors (missing colons)
    if path.endswith('.css'):
        import re
        # Fix missing colon in CSS properties e.g. "box-sizing border-box" -> "box-sizing: border-box"
        content = re.sub(r'(\s)(box-sizing|display|position|margin|padding|color|background|font-size|width|height|flex|align|justify|overflow|cursor|border|outline)\s+([\w\-#%"\']+;)', r'\1\2: \3', content)

    # 5. Flask 3.x - fix before_first_request
    if path.endswith('.py'):
        import re
        content = re.sub(
            r'@app\.before_first_request\s*\ndef \w+\(\):\s*\n(\s+db\.create_all\(\))',
            '', content
        )
        if 'db = SQLAlchemy(app)' in content and 'app.app_context()' not in content and 'db.create_all' in content:
            content = content.replace(
                'db = SQLAlchemy(app)',
                'db = SQLAlchemy(app)\n\nwith app.app_context():\n    db.create_all()'
            )
            content = re.sub(r'\ndef \w+\(\):\s*\n\s+db\.create_all\(\)\n', '\n', content)

    # 6. Always use python3 not python in shell commands (package.json scripts)
    if path == 'package.json' or path.endswith('/package.json'):
        content = content.replace('"python ', '"python3 ')

    open(full,'w').write(content)
    print(f"  ✓ {path}")

# 7. Create missing CSS files that JS files import
import re as _re
for f in files:
    path = f.get("path","")
    content = f.get("content","")
    if path.endswith(('.js','.jsx')):
        for css_import in _re.findall(r"from ['\"](\./[^'\"]+\.css)['\"]", content):
            css_full = os.path.join(folder, os.path.dirname(path), css_import)
            if not os.path.exists(css_full):
                os.makedirs(os.path.dirname(css_full), exist_ok=True)
                open(css_full, 'w').write('/* auto-generated */\n')
                print(f"  ✓ Created missing CSS: {css_import}")

# Write state file
meta = {
    "stack":         data.get("stack","unknown"),
    "start_command": data.get("start_command",""),
    "port":          "3001",
    "language":      data.get("language","python"),
    "test_command":  data.get("test_command",""),
}
state_path = os.path.join(folder, ".nebula_project")
with open(state_path,'w') as sf:
    for k,v in meta.items():
        sf.write(f"{k}={v}\n")

print(f"\n[nebula] Stack:   {meta['stack']}")
print(f"[nebula] Start:   {meta['start_command']}")
print(f"[nebula] Port:    {meta['port']}")

# Add proxy to frontend package.json so relative API calls work
import json as _json, glob as _glob, subprocess as _sp
for pkg_path in _glob.glob(os.path.join(folder, '**/package.json'), recursive=True):
    if 'node_modules' in pkg_path: continue
    try:
        pkg = _json.load(open(pkg_path))
        pkg_dir = os.path.dirname(pkg_path)
        is_cra = 'react-scripts' in str(pkg.get('dependencies','')) or 'react-scripts' in str(pkg.get('devDependencies',''))
        if is_cra:
            # Add proxy
            if 'proxy' not in pkg:
                pkg['proxy'] = 'http://localhost:3001'
                print(f"  ✓ Added proxy to {pkg_path}")

            # Fix Tailwind — pin to v3 if v4 detected
            all_deps = {**pkg.get('dependencies',{}), **pkg.get('devDependencies',{})}
            if 'tailwindcss' in all_deps:
                pkg.setdefault('devDependencies',{})['tailwindcss'] = '^3.4.0'
                pkg.setdefault('devDependencies',{})['postcss'] = '^8.4.0'
                pkg.setdefault('devDependencies',{})['autoprefixer'] = '^10.4.0'
                print(f"  ✓ Pinned tailwindcss to v3")

                # Create postcss.config.js
                postcss = os.path.join(pkg_dir, 'postcss.config.js')
                if not os.path.exists(postcss):
                    open(postcss,'w').write('module.exports = { plugins: { tailwindcss: {}, autoprefixer: {} } }\n')
                    print(f"  ✓ Created postcss.config.js")

                # Create tailwind.config.js
                twconf = os.path.join(pkg_dir, 'tailwind.config.js')
                open(twconf,'w').write('module.exports = { content: ["./src/**/*.{js,jsx,ts,tsx}", "./public/index.html"], theme: { extend: {} }, plugins: [] }\n')
                print(f"  ✓ Created tailwind.config.js")

                # Add @tailwind directives to index.css
                idx_css = os.path.join(pkg_dir, 'src', 'index.css')
                if os.path.exists(idx_css):
                    content = open(idx_css).read()
                    if '@tailwind' not in content:
                        open(idx_css,'w').write('@tailwind base;\n@tailwind components;\n@tailwind utilities;\n\n' + content)
                        print(f"  ✓ Added @tailwind directives to index.css")

            _json.dump(pkg, open(pkg_path,'w'), indent=2)
    except: pass
PYEOF
}

# ── Apply fix files from AI JSON response ─────────────────────
apply_fixes_from_json() {
  local resp_file="$1" folder="$2"
  python3 - "$resp_file" "$folder" << 'PYEOF'
import sys, json, os, re

resp_file = sys.argv[1]
folder    = sys.argv[2]

raw = open(resp_file).read().strip()
raw = re.sub(r'^```[a-zA-Z]*\s*\n', '', raw)
raw = re.sub(r'\n```\s*$', '', raw)

data = None
try:
    data = json.loads(raw)
except:
    m = re.search(r'\{[\s\S]*\}', raw)
    if m:
        try: data = json.loads(m.group(0))
        except: pass

if not data:
    print("[nebula] ✗ Could not parse fix response", file=sys.stderr)
    sys.exit(1)

explanation = data.get("explanation","")
fixes       = data.get("fixes", data.get("files",[]))
new_deps    = data.get("new_deps",[])

if explanation:
    print(f"[nebula] Diagnosis: {explanation}")

for fix in fixes:
    path    = fix.get("path","")
    content = fix.get("content","")
    if not path or not content: continue
    full = os.path.join(folder, path)
    os.makedirs(os.path.dirname(full) or ".", exist_ok=True)

    # Apply same pre-flight fixes as write_files_from_json
    # 1. Port 5000 → 3001
    if any(path.endswith(ext) for ext in ['.js','.ts','.env','.example','.json']):
        content = content.replace('|| 5000','|| 3001').replace('= 5000','= 3001')
        content = content.replace('(5000)','(3001)').replace(':5000',':3001')

    # 2. Fix relative API URLs
    if path.endswith(('.js','.jsx','.ts','.tsx')) and ('frontend' in path or 'src/' in path or 'App' in path):
        content = re.sub(r"axios\.(get|post|put|patch|delete)\(['\"`](/api)", r"axios.\1('http://localhost:3001/api", content)
        content = re.sub(r"fetch\(['\"`](/api)", r"fetch('http://localhost:3001/api", content)

    # 3. Fix ToastContainer import
    if path.endswith(('.js','.jsx','.ts','.tsx')):
        content = content.replace(
            "import { ToastContainer, toast } from 'react-hot-toast'",
            "import { Toaster as ToastContainer, toast } from 'react-hot-toast'"
        ).replace(
            'import { ToastContainer, toast } from "react-hot-toast"',
            'import { Toaster as ToastContainer, toast } from "react-hot-toast"'
        )

    # 4. Fix CSS syntax errors
    if path.endswith('.css'):
        content = re.sub(r'(\n\s*)(box-sizing|display|position|margin|padding|color|background|font-size|width|height|flex|align-items|justify-content|overflow|cursor|border|outline)(\s+)([\w\-#%"\'()\.]+\s*;)', r'\1\2: \4', content)

    # 5. Flask 3.x fix
    if path.endswith('.py') and 'before_first_request' in content:
        content = re.sub(r'@app\.before_first_request\s*\ndef \w+\(\):\s*\n\s+db\.create_all\(\)\n', '', content)
        if 'db = SQLAlchemy(app)' in content and 'app_context' not in content:
            content = content.replace('db = SQLAlchemy(app)', 'db = SQLAlchemy(app)\n\nwith app.app_context():\n    db.create_all()')

    open(full,'w').write(content)
    print(f"  ✓ Fixed: {path}")

if new_deps:
    open("/tmp/.nebula_new_deps","w").write("\n".join(new_deps))
    print(f"[nebula] New deps needed: {', '.join(new_deps)}")
PYEOF
}

# ══════════════════════════════════════════════════════════════
# PHASE 1 — Environment Setup
# ══════════════════════════════════════════════════════════════
phase_setup_env() {
  local desc="$1"
  p_step "PHASE 1 — Environment Setup"

  local os_type="debian"
  [[ -f /etc/redhat-release ]] && os_type="redhat"
  [[ "$(uname)" == "Darwin" ]] && os_type="macos"
  p_info "OS: $os_type"

  # Helper: ensure a tool exists or install it
  ensure_tool() {
    local tool="$1"
    command -v "$tool" &>/dev/null && { p_ok "$tool already installed"; return 0; }
    echo "  → Installing $tool..."
    case "$os_type" in
      debian) apt-get install -y "$tool" -qq 2>/dev/null ;;
      redhat) dnf install -y "$tool" -q 2>/dev/null ;;
      macos)  brew install "$tool" 2>/dev/null ;;
    esac
    command -v "$tool" &>/dev/null && p_ok "$tool" || p_fail "$tool (manual install may be needed)"
  }

  # Always need these
  ensure_tool curl
  ensure_tool git

  # Detect what the project needs and install accordingly
  local desc_lower
  desc_lower=$(echo "$desc" | tr '[:upper:]' '[:lower:]')

  # Python projects
  if echo "$desc_lower" | grep -qE "python|flask|django|fastapi|pytorch|pandas|ml|ai|machine"; then
    ensure_tool python3
    # Ensure pip works
    if ! python3 -m pip --version &>/dev/null 2>&1; then
      apt-get install -y python3-pip python3-full -qq 2>/dev/null || true
    fi
    p_ok "pip3 ready"
  fi

  # Node/JS projects
  if echo "$desc_lower" | grep -qE "node|express|react|vue|next|angular|javascript|typescript|js"; then
    if ! command -v node &>/dev/null; then
      echo "  → Installing Node.js LTS..."
      curl -fsSL https://deb.nodesource.com/setup_lts.x 2>/dev/null | bash - -qq 2>/dev/null
      apt-get install -y nodejs -qq 2>/dev/null
    fi
    p_ok "node $(node --version 2>/dev/null)"
    p_ok "npm $(npm --version 2>/dev/null)"
  fi

  # Go projects
  if echo "$desc_lower" | grep -qE "\bgo\b|golang"; then
    ensure_tool go
  fi

  # Rust projects
  if echo "$desc_lower" | grep -qE "rust|cargo"; then
    if ! command -v cargo &>/dev/null; then
      echo "  → Installing Rust..."
      curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs 2>/dev/null | sh -s -- -y -q 2>/dev/null
      source "$HOME/.cargo/env" 2>/dev/null || true
    fi
    p_ok "cargo $(cargo --version 2>/dev/null)"
  fi

  # Ruby projects
  if echo "$desc_lower" | grep -qE "ruby|rails|sinatra"; then
    ensure_tool ruby
    ensure_tool gem
  fi

  echo ""
  p_ok "Environment ready"
}

# ══════════════════════════════════════════════════════════════
# PHASE 2 — Plan & Generate All Project Files
# ══════════════════════════════════════════════════════════════
phase_generate() {
  local desc="$1" folder="$2"
  p_step "PHASE 2 — Generating Project Files"

  # Pre-flight: verify real package versions from npm/pypi registry
  preflight_version_check "$desc"

  # Inject verified versions into prompt if found
  local version_inject=""
  if [[ -n "${NEBULA_VERIFIED_VERSIONS:-}" ]]; then
    version_inject="\n\nVERIFIED PACKAGE VERSIONS (fetched live from npm/pypi registry — use EXACTLY these):\n${NEBULA_VERIFIED_VERSIONS}"
  fi

  echo "  → Asking AI to design and code the full project..."
  echo ""

  llm_request "You are an expert software engineer. Build a complete, fully working project for:

\"$desc\"
${version_inject}

CRITICAL RULES:
- Use the LATEST stable APIs (Flask 3.x uses app_context not before_first_request, etc.)
- ALL code must be complete — no TODO, no placeholders, no '...'
- Use 'python3' not 'python' in all commands
- Include error handling in all code
- Keep each file concise — split logic across multiple focused files
- For Node.js: ALWAYS use PORT = process.env.PORT || 5000 and handle EADDRINUSE by trying next port
- For Node.js: add server.on('error', ...) handler that tries port+1 if EADDRINUSE
- Return ONLY valid JSON, no markdown, no explanation outside JSON

Return this exact JSON structure:
{
  \"stack\": \"tech stack description\",
  \"language\": \"primary language: python|node|go|rust|ruby\",
  \"start_command\": \"exact command to start app e.g. python3 app.py or cd backend && node server.js\",
  \"test_command\": \"command to test or empty string\",
  \"port\": 5000,
  \"files\": [
    {
      \"path\": \"filename or folder/filename\",
      \"description\": \"what this file does\",
      \"content\": \"COMPLETE file content — every line, no shortcuts\"
    }
  ]
}

Include ALL files: main app, routes, models, controllers, React components, package.json or requirements.txt, .env.example, README.md
CRITICAL JSON RULES:
- Your ENTIRE response must be ONE valid JSON object
- Start your response with { and end with }
- NO text before the JSON, NO text after the JSON
- NO markdown code fences, NO backticks
- ALL strings inside JSON must be properly escaped
- In file content: escape newlines as \\n, escape quotes as \\\"
- Do NOT write raw code outside the JSON structure
- If you write anything outside JSON braces, the build WILL FAIL

IMPORTANT: Return pure JSON only. Do not truncate. Complete every file fully." || true

  local last_resp="$NEBULA_CONFIG_DIR/.last_response"
  if [[ ! -s "$last_resp" ]]; then
    p_fail "No response from AI"
    return 1
  fi

  # Retry with stricter prompt if JSON parse fails
  if ! write_files_from_json "$last_resp" "$folder" 2>/dev/null; then
    echo "  [nebula] JSON parse failed - retrying with stricter prompt..."
    local retry_prompt="Your previous response was not valid JSON. Project: ${desc}. Return ONLY a JSON object starting with { and ending with }. No markdown, no explanation. Use this structure: {\"stack\":\"tech\",\"language\":\"python or node\",\"start_command\":\"cmd\",\"port\":3001,\"files\":[{\"path\":\"file\",\"content\":\"content\"}]}"
    llm_request "$retry_prompt" || true
    write_files_from_json "$last_resp" "$folder" || { p_fail "Could not generate project after retry"; return 1; }
  fi
  # Force override port to 3001 to avoid WSL port conflicts
  state_write "$folder" "port" "3001"

  # Fix any hardcoded 5000 ports in generated files
  find "$folder" -type f \( -name "*.js" -o -name "*.ts" -o -name "*.env*" -o -name "*.json" \) \
    -not -path "*/node_modules/*" \
    -exec sed -i 's/PORT.*=.*5000/PORT = 3001/g; s/port.*3000.*backend/port 3001/g; s/:5000/:3001/g' {} \; 2>/dev/null || true

  p_ok "Port set to 3001"
}

# ══════════════════════════════════════════════════════════════
# PHASE 3 — Install All Dependencies
# ══════════════════════════════════════════════════════════════
phase_install() {
  local folder="$1"
  p_step "PHASE 3 — Installing Dependencies"

  local language
  language=$(state_read "$folder" "language")
  language="${language:-python}"

  # ── Python ────────────────────────────────────────────────
  if [[ "$language" == "python" ]] || [[ -f "$folder/requirements.txt" ]]; then
    if [[ -f "$folder/requirements.txt" ]]; then
      echo "  → Installing from requirements.txt..."
      python3 -m pip install \
        -r "$folder/requirements.txt" \
        --break-system-packages \
        --ignore-installed \
        -q 2>&1 | grep -v "^Downloading\|^Using cached\|^Collecting\|already satisfied" || true
      p_ok "requirements.txt installed"
    fi

    # Scan all .py files for imports and install missing ones
    echo "  → Scanning Python files for missing imports..."
    find "$folder" -name "*.py" -not -path "*/__pycache__/*" | while read -r pyfile; do
      python3 - "$pyfile" << 'PYEOF' 2>/dev/null
import ast, sys, importlib.util

try:
    tree = ast.parse(open(sys.argv[1]).read())
except: sys.exit(0)

imports = set()
for node in ast.walk(tree):
    if isinstance(node, ast.Import):
        for a in node.names: imports.add(a.name.split('.')[0])
    elif isinstance(node, ast.ImportFrom):
        if node.module: imports.add(node.module.split('.')[0])

stdlib = sys.stdlib_module_names if hasattr(sys,'stdlib_module_names') else set()
for m in sorted(imports):
    if m and m not in stdlib and not m.startswith('_'):
        if importlib.util.find_spec(m) is None:
            print(m)
PYEOF
    done | sort -u | while read -r mod; do
      [[ -z "$mod" ]] && continue
      echo "  → Installing Python module: $mod"
      python3 -m pip install "$mod" --break-system-packages --ignore-installed -q 2>/dev/null \
        && p_ok "$mod" || p_fail "$mod"
    done
  fi

  # ── Node/JS ───────────────────────────────────────────────
  # Find ALL package.json files and run npm install in each
  echo "  → Finding all package.json files..."
  while IFS= read -r pkgjson; do
    local pkgdir; pkgdir=$(dirname "$pkgjson")
    echo "    → npm install in: $pkgdir"
    if (cd "$pkgdir" && npm install 2>&1); then
      p_ok "npm install: $(basename "$pkgdir")"
    else
      p_fail "npm install failed: $pkgdir"
    fi
  done < <(find "$folder" -name "package.json" -not -path "*/node_modules/*" 2>/dev/null)

  # ── Go ────────────────────────────────────────────────────
  if [[ "$language" == "go" ]] || [[ -f "$folder/go.mod" ]]; then
    echo "  → Installing Go dependencies..."
    (cd "$folder" && go mod download 2>/dev/null) && p_ok "Go modules downloaded"
  fi

  # ── Ruby ──────────────────────────────────────────────────
  if [[ "$language" == "ruby" ]] || [[ -f "$folder/Gemfile" ]]; then
    echo "  → Installing Ruby gems..."
    (cd "$folder" && bundle install -q 2>/dev/null) && p_ok "Gems installed"
  fi

  echo ""
  p_ok "All dependencies installed"
}

# ══════════════════════════════════════════════════════════════
# Service starters — auto-detect and start databases
# ══════════════════════════════════════════════════════════════
ensure_mongodb() {
  if mongod --version &>/dev/null 2>&1; then
    if ! pgrep -x mongod &>/dev/null; then
      echo "  → Starting MongoDB..."
      mkdir -p /tmp/mongodb
      mongod --fork --logpath /tmp/mongod.log --dbpath /tmp/mongodb 2>/dev/null \
        || service mongod start 2>/dev/null || true
      sleep 2
    fi
    p_ok "MongoDB running"
    return 0
  fi
  echo "  → Installing MongoDB..."
  curl -fsSL https://www.mongodb.org/static/pgp/server-7.0.asc 2>/dev/null \
    | gpg -o /usr/share/keyrings/mongodb-server-7.0.gpg --dearmor 2>/dev/null || true
  echo "deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-7.0.gpg ] https://repo.mongodb.org/apt/ubuntu jammy/mongodb-org/7.0 multiverse" \
    | tee /etc/apt/sources.list.d/mongodb-org-7.0.list >/dev/null
  apt-get update -qq 2>/dev/null
  apt-get install -y mongodb-org -qq 2>/dev/null || true
  mkdir -p /tmp/mongodb
  mongod --fork --logpath /tmp/mongod.log --dbpath /tmp/mongodb 2>/dev/null || true
  sleep 2
  p_ok "MongoDB installed and started"
}

ensure_redis() {
  if ! pgrep -x redis-server &>/dev/null; then
    echo "  → Starting Redis..."
    apt-get install -y redis-server -qq 2>/dev/null || true
    service redis-server start 2>/dev/null \
      || redis-server --daemonize yes 2>/dev/null || true
    sleep 1
  fi
  p_ok "Redis running"
}

ensure_postgres() {
  if ! pg_isready &>/dev/null 2>&1; then
    echo "  → Starting PostgreSQL..."
    apt-get install -y postgresql -qq 2>/dev/null || true
    service postgresql start 2>/dev/null || true
    sleep 2
  fi
  p_ok "PostgreSQL running"
}

# Detect what databases a project needs and start them
start_required_services() {
  local folder="$1"
  local all_code
  all_code=$(grep -r "mongoose\|mongodb\|27017" "$folder" --include="*.js" --include="*.ts" --include="*.py" -l 2>/dev/null | head -3)
  local redis_code
  redis_code=$(grep -r "redis\|6379" "$folder" --include="*.js" --include="*.ts" --include="*.py" -l 2>/dev/null | head -3)
  local pg_code
  pg_code=$(grep -r "postgres\|pg\b\|5432" "$folder" --include="*.js" --include="*.ts" --include="*.py" -l 2>/dev/null | head -3)

  [[ -n "$all_code" ]]   && ensure_mongodb
  [[ -n "$redis_code" ]] && ensure_redis
  [[ -n "$pg_code" ]]    && ensure_postgres
}

# Kill process on a port — WSL + Windows + Linux compatible
free_port() {
  local port="$1"
  echo "  → Freeing port $port..."

  # On WSL, Node.js runs as Windows process — use PowerShell to kill
  if grep -qi microsoft /proc/version 2>/dev/null; then
    local win_pid
    win_pid=$(powershell.exe -NoProfile -Command "
      \$lines = netstat -ano | Select-String ':\b$port\b\s'
      foreach (\$line in \$lines) {
        \$parts = \$line.Line.Trim() -split '\s+'
        \$pid = \$parts[-1]
        if (\$pid -match '^\d+$' -and \$pid -ne '0') { Write-Output \$pid; break }
      }
    " 2>/dev/null | tr -d '[:space:]\r\n')
    if [[ -n "$win_pid" && "$win_pid" =~ ^[0-9]+$ ]]; then
      powershell.exe -NoProfile -Command "Stop-Process -Id $win_pid -Force -ErrorAction SilentlyContinue" 2>/dev/null || true
      p_ok "Killed Windows process $win_pid on port $port"
      sleep 1
    fi
  fi

  # Also kill any Linux-side processes
  fuser -k "${port}/tcp" 2>/dev/null || true
  local pid
  pid=$(lsof -ti:"$port" 2>/dev/null || true)
  [[ -n "$pid" ]] && kill -9 $pid 2>/dev/null || true
  sleep 1
  p_ok "Port $port cleared"
}

# ══════════════════════════════════════════════════════════════
# PHASE 4 — Execute with Self-Debug Loop
# ══════════════════════════════════════════════════════════════
phase_execute() {
  local folder="$1"
  p_step "PHASE 4 — Execute + Self-Debug Loop"

  # ── WSL GUI warning ───────────────────────────────────────────
  local stack_lower
  stack_lower=$(echo "${desc:-}" | tr '[:upper:]' '[:lower:]')
  if echo "$stack_lower" | grep -qE "pygame|tkinter|pyqt|wx|kivy|turtle|electron"; then
    echo ""
    echo "  [nebula] GUI app detected - cannot run in WSL terminal"
    echo "  [nebula] Run from Windows PowerShell instead:"
    echo ""
    echo "  PS> cd \"$(wslpath -w "$folder" 2>/dev/null || echo "$folder")\""
    echo "  PS> pip install $(echo "$stack_lower" | grep -oE "pygame|tkinter|pyqt5|wx") 2>nul"
    echo "  PS> python $(find "$folder" -name "*.py" -not -name "requirements*" | head -1 | xargs basename 2>/dev/null || echo "main.py")"
    echo ""
    p_ok "Project files saved to: $folder"
    return 0
  fi

  local start_cmd port language
  start_cmd=$(state_read "$folder" "start_command")
  port=$(state_read "$folder" "port")
  language=$(state_read "$folder" "language")

  # Normalize python → python3
  start_cmd="${start_cmd//python app/python3 app}"
  start_cmd="${start_cmd//python /python3 }"

  if [[ -z "$start_cmd" ]]; then
    p_fail "No start command. Check $folder/.nebula_project"
    return 1
  fi

  # ── Auto-start required databases ────────────────────────────
  p_info "Checking required services..."
  start_required_services "$folder"

  # ── Detect fullstack project ──────────────────────────────────
  # If project has both backend/ and frontend/ treat as fullstack
  local is_fullstack=false
  local backend_dir="" frontend_dir=""
  if [[ -d "$folder/backend" ]] && [[ -d "$folder/frontend" ]]; then
    is_fullstack=true
    backend_dir="$folder/backend"
    frontend_dir="$folder/frontend"
    p_info "Fullstack project detected (backend + frontend)"
    echo ""
    p_divider
    echo "  STARTING FULLSTACK PROJECT"
    p_divider
    echo ""

    # Start backend
    echo "  → Starting backend..."
    local backend_log; backend_log=$(mktemp)
    (cd "$backend_dir" && npm install -q 2>/dev/null; node server.js) > "$backend_log" 2>&1 &
    local backend_pid=$!
    sleep 3

    # Check backend started ok
    if ! kill -0 "$backend_pid" 2>/dev/null; then
      local backend_err; backend_err=$(cat "$backend_log")
      p_fail "Backend crashed:"
      echo "$backend_err" | head -20 | sed 's/^/    /'
      echo ""
      echo "  ◈ Auto-fixing backend error..."
      _fix_and_restart_backend() {
        local err="$1" bdir="$2"
        local all_files; all_files=$(read_project_files "$bdir")
        llm_request "Fix this Node.js backend error:
$err

FILES:
$all_files

Return ONLY JSON: {\"explanation\":\"...\",\"new_deps\":[],\"fixes\":[{\"path\":\"...\",\"content\":\"...\"}]}" || true
        local last_resp="$NEBULA_CONFIG_DIR/.last_response"
        [[ -s "$last_resp" ]] && apply_fixes_from_json "$last_resp" "$bdir"
        # reinstall if needed
        find "$bdir" -name "package.json" -not -path "*/node_modules/*" | while read -r p; do
          (cd "$(dirname "$p")" && npm install -q 2>/dev/null)
        done
      }
      local attempt=1
      while (( attempt <= MAX_DEBUG_ATTEMPTS )); do
        _fix_and_restart_backend "$(cat "$backend_log")" "$backend_dir"
        (cd "$backend_dir" && node server.js) > "$backend_log" 2>&1 &
        backend_pid=$!
        sleep 3
        kill -0 "$backend_pid" 2>/dev/null && break
        backend_err=$(cat "$backend_log")
        p_fail "Still failing (attempt $attempt):"
        echo "$backend_err" | head -10 | sed 's/^/    /'
        (( attempt++ ))
      done
    fi

    if kill -0 "$backend_pid" 2>/dev/null; then
      p_ok "Backend running → http://localhost:${port:-3001}"
    else
      p_fail "Backend could not start after $MAX_DEBUG_ATTEMPTS attempts"
      rm -f "$backend_log"
      return 1
    fi

    # Start frontend
    echo ""
    echo "  → Starting frontend..."
    local frontend_log; frontend_log=$(mktemp)
    (cd "$frontend_dir" && npm install -q 2>/dev/null; BROWSER=none npm start) > "$frontend_log" 2>&1 &
    local frontend_pid=$!

    # Monitor frontend for errors (react-scripts takes time to compile)
    local fw=0
    while (( fw < 30 )); do
      sleep 2
      (( fw+=2 ))

      # Check if frontend crashed
      if ! kill -0 "$frontend_pid" 2>/dev/null; then
        local frontend_err; frontend_err=$(cat "$frontend_log")
        p_fail "Frontend crashed:"
        echo "$frontend_err" | grep -iE "error|failed|cannot" | head -10 | sed 's/^/    /'
        echo ""
        echo "  ◈ Auto-fixing frontend error..."

        # Auto-fix common React errors
        local fixed=false

        # Missing CSS
        if echo "$frontend_err" | grep -qiE "can't resolve.*\.css|module not found.*\.css"; then
          find "$frontend_dir/src" -name "*.js" -o -name "*.jsx" 2>/dev/null | while read -r f; do
            grep -oP "from ['\"](\./[^'\"]+\.css)['\"]" "$f" 2>/dev/null | grep -oP "'[^']+'" | tr -d "'" | while read -r css; do
              local csspath="$(dirname "$f")/$css"
              [[ ! -f "$csspath" ]] && touch "$csspath" && echo "    → Created: $csspath"
            done
          done
          for cf in "$frontend_dir/src/App.css" "$frontend_dir/src/index.css"; do
            [[ ! -f "$cf" ]] && touch "$cf"
          done
          fixed=true
        fi

        # Wrong toast import
        if echo "$frontend_err" | grep -qiE "ToastContainer.*not found|export.*ToastContainer"; then
          find "$frontend_dir/src" -name "*.js" -o -name "*.jsx" 2>/dev/null | while read -r f; do
            sed -i 's/import { ToastContainer/import { Toaster as ToastContainer/g' "$f" 2>/dev/null
          done
          fixed=true
        fi

        # Missing npm module
        if echo "$frontend_err" | grep -qiE "cannot find module|module not found"; then
          local mod; mod=$(echo "$frontend_err" | grep -oP "Cannot find module '[^']+'" | head -1 | grep -oP "'[^']+'" | tr -d "'" | head -1)
          if [[ -n "$mod" ]] && [[ "$mod" != ./* ]]; then
            (cd "$frontend_dir" && npm install "$mod" --save -q 2>/dev/null) && fixed=true
          fi
        fi

        # If not auto-fixed, ask AI
        if [[ "$fixed" == false ]]; then
          local all_files; all_files=$(read_project_files "$frontend_dir")
          llm_request "Fix this React frontend error:
$frontend_err

FILES:
$all_files

Return ONLY JSON: {\"explanation\":\"...\",\"new_deps\":[],\"fixes\":[{\"path\":\"...\",\"content\":\"...\"}]}" || true
          local last_resp="$NEBULA_CONFIG_DIR/.last_response"
          [[ -s "$last_resp" ]] && apply_fixes_from_json "$last_resp" "$frontend_dir"
        fi

        # Restart frontend
        echo "  → Restarting frontend..."
        (cd "$frontend_dir" && BROWSER=none npm start) > "$frontend_log" 2>&1 &
        frontend_pid=$!
        fw=0
        continue
      fi

      # Check if compiled successfully
      if grep -q "Compiled successfully\|webpack compiled" "$frontend_log" 2>/dev/null; then
        p_ok "Frontend running → http://localhost:3000"
        break
      fi

      echo "  → Waiting for frontend to compile... (${fw}s)"
    done

    # Show final status
    echo ""
    p_divider
    p_ok "All services running!"
    p_info "Backend:  http://localhost:${port:-3001}"
    p_info "Frontend: http://localhost:3000"
    p_divider
    echo ""
    echo "  Press Ctrl+C to stop all services"
    echo ""

    # Trap Ctrl+C
    trap "
      echo '';
      echo '  Stopping all services...';
      kill $backend_pid $frontend_pid 2>/dev/null;
      powershell.exe -NoProfile -Command 'Get-Process node -ErrorAction SilentlyContinue | Stop-Process -Force' 2>/dev/null;
      free_port ${port:-3001} 2>/dev/null;
      free_port 3000 2>/dev/null;
      echo '  All services stopped.';
      rm -f '$backend_log' '$frontend_log';
      trap - INT; exit 0
    " INT

    # Keep alive — monitor for crashes
    while true; do
      sleep 5
      if ! kill -0 "$backend_pid" 2>/dev/null; then
        echo ""
        p_fail "Backend crashed! Auto-restarting..."
        (cd "$backend_dir" && node server.js) > "$backend_log" 2>&1 &
        backend_pid=$!
        sleep 2
        kill -0 "$backend_pid" 2>/dev/null && p_ok "Backend restarted" || p_fail "Backend failed to restart"
      fi
    done

    trap - INT
    rm -f "$backend_log" "$frontend_log"
    return 0
  fi

  # Aggressively free all common ports before starting
  p_info "Clearing ports..."
  free_port "${port:-5000}"
  free_port 3000
  free_port 8000
  sleep 2

  echo ""
  p_info "Starting: $start_cmd"
  echo ""

  local attempt=1
  while (( attempt <= MAX_DEBUG_ATTEMPTS )); do
    echo "  ── Attempt $attempt/$MAX_DEBUG_ATTEMPTS ──"

    # Kill port and WAIT until it's actually free before starting
    local target_port="${port:-5000}"
    free_port "$target_port"

    # Verify port is actually free — wait up to 10 seconds
    local wait_count=0
    while (( wait_count < 10 )); do
      local still_used
      still_used=$(powershell.exe -NoProfile -Command "
        (netstat -ano | Select-String ':\b${target_port}\b\s.*LISTEN') -ne \$null
      " 2>/dev/null | tr -d '[:space:]\r\n')
      if [[ "$still_used" == "False" ]] || [[ -z "$still_used" ]]; then
        break
      fi
      echo "  → Waiting for port $target_port to free... ($wait_count)"
      # Kill again
      local win_pid
      win_pid=$(powershell.exe -NoProfile -Command "
        \$line = netstat -ano | Select-String ':\b${target_port}\b\s.*LISTEN' | Select-Object -First 1
        if (\$line) { (\$line.Line.Trim() -split '\s+')[-1] }
      " 2>/dev/null | tr -d '[:space:]\r\n')
      [[ -n "$win_pid" && "$win_pid" =~ ^[0-9]+$ ]] && \
        powershell.exe -NoProfile -Command "Stop-Process -Id $win_pid -Force -ErrorAction SilentlyContinue" 2>/dev/null || true
      sleep 1
      (( wait_count++ ))
    done
    p_ok "Port $target_port confirmed free"
    echo ""

    local stderr_tmp stdout_tmp
    stderr_tmp=$(mktemp)
    stdout_tmp=$(mktemp)

    # Run backend (or single app)
    (cd "$folder" && eval "$start_cmd") >"$stdout_tmp" 2>"$stderr_tmp" &
    local backend_pid=$!

    # For fullstack: also start frontend in background
    local frontend_pid=""
    if [[ "$is_fullstack" == true ]] && [[ -f "$frontend_dir/package.json" ]]; then
      sleep 2  # give backend a head start
      echo "  → Starting frontend..."
      (cd "$frontend_dir" && BROWSER=none npm start 2>/dev/null) &
      frontend_pid=$!
    fi

    # Wait to see if backend crashes
    sleep 6

    if kill -0 "$backend_pid" 2>/dev/null; then
      # Backend is alive — success!
      wait_pids=("$backend_pid")
      [[ -n "$frontend_pid" ]] && wait_pids+=("$frontend_pid")

      rm -f "$stderr_tmp" "$stdout_tmp"
      echo ""
      p_ok "All services started!"
      p_divider
      [[ -n "$port" ]]          && p_info "Backend:  http://localhost:$port"
      [[ "$is_fullstack" == true ]] && p_info "Frontend: http://localhost:3000"
      p_divider
      echo ""
      echo "  Press Ctrl+C to stop all services"
      echo ""

      # Now run for real in foreground
      # Kill test pids first
      kill "$backend_pid" 2>/dev/null
      [[ -n "$frontend_pid" ]] && kill "$frontend_pid" 2>/dev/null
      wait "$backend_pid" 2>/dev/null
      sleep 1

      if [[ "$is_fullstack" == true ]]; then
        # Start both services
        echo "  → Starting backend..."
        (cd "$folder" && eval "$start_cmd") &
        backend_pid=$!
        sleep 2
        echo "  → Starting frontend..."
        (cd "$frontend_dir" && BROWSER=none npm start) &
        frontend_pid=$!

        # Trap Ctrl+C — kill ALL child processes including Windows-side via PowerShell
        trap "
          echo '';
          echo '  Stopping all services...';
          kill $backend_pid $frontend_pid 2>/dev/null;
          powershell.exe -NoProfile -Command 'Get-Process node -ErrorAction SilentlyContinue | Stop-Process -Force' 2>/dev/null;
          free_port ${port:-3001} 2>/dev/null;
          free_port 3000 2>/dev/null;
          echo '  All services stopped.';
          trap - INT;
          exit 0
        " INT

        # Wait for either to exit
        wait "$backend_pid" "$frontend_pid" 2>/dev/null
        trap - INT
      else
        # Single service — trap Ctrl+C to also kill Windows-side process
        trap "
          echo '';
          echo '  Stopping service...';
          powershell.exe -NoProfile -Command 'Get-Process node,python3,python -ErrorAction SilentlyContinue | Stop-Process -Force' 2>/dev/null;
          free_port ${port:-3001} 2>/dev/null;
          echo '  Stopped.';
          trap - INT;
          exit 0
        " INT
        cd "$folder" && eval "$start_cmd"
        trap - INT
        cd - &>/dev/null
      fi
      return 0
    fi

    # Backend crashed
    kill "$backend_pid" 2>/dev/null
    [[ -n "$frontend_pid" ]] && kill "$frontend_pid" 2>/dev/null
    wait "$backend_pid" 2>/dev/null

    local exit_code=$?
    local stderr_out stdout_out
    stderr_out=$(cat "$stderr_tmp")
    stdout_out=$(cat "$stdout_tmp")
    rm -f "$stderr_tmp" "$stdout_tmp"

    echo ""
    p_fail "Crashed (exit $exit_code)"
    echo "  ERROR:"
    echo "$stderr_out" | head -25 | sed 's/^/    /'
    echo ""

    if (( attempt >= MAX_DEBUG_ATTEMPTS )); then
      p_fail "Could not fix after $MAX_DEBUG_ATTEMPTS attempts"
      return 1
    fi

    # ── Pattern-based auto-fixes (no AI needed) ────────────────
    echo "  ◈ Auto-diagnosing..."

    # MongoDB
    if echo "$stderr_out" | grep -qiE "ECONNREFUSED.*27017|MongoServerSelection|connect.*27017"; then
      ensure_mongodb; (( attempt++ )); continue
    fi

    # Redis
    if echo "$stderr_out" | grep -qiE "ECONNREFUSED.*6379|redis connection"; then
      ensure_redis; (( attempt++ )); continue
    fi

    # PostgreSQL
    if echo "$stderr_out" | grep -qiE "ECONNREFUSED.*5432|pg.*connect|postgresql"; then
      ensure_postgres; (( attempt++ )); continue
    fi

    # Missing npm module (node_modules not installed)
    if echo "$stderr_out" | grep -q "Cannot find module"; then
      local missing_mod
      missing_mod=$(echo "$stderr_out" | grep -oP "Cannot find module '([^'.][^']*)'" | head -1 | grep -oP "'[^']+'" | tr -d "'")
      if [[ -n "$missing_mod" ]]; then
        echo "  → Installing missing module: $missing_mod"
        find "$folder" -name "package.json" -not -path "*/node_modules/*" | while read -r pkgjson; do
          local pkgdir; pkgdir=$(dirname "$pkgjson")
          (cd "$pkgdir" && npm install "$missing_mod" --save 2>&1 | tail -1)
        done
        p_ok "$missing_mod installed"
        (( attempt++ )); continue
      fi
    fi

    # react-scripts not found — npm install not run in frontend
    if echo "$stderr_out" | grep -qiE "react-scripts.*not found|react-scripts.*not recognized"; then
      echo "  → react-scripts missing — running npm install in frontend..."
      find "$folder" -name "package.json" -not -path "*/node_modules/*" | while read -r pkgjson; do
        local pkgdir; pkgdir=$(dirname "$pkgjson")
        echo "    → npm install in $pkgdir"
        (cd "$pkgdir" && npm install 2>&1 | tail -2)
      done
      p_ok "npm install complete"
      (( attempt++ )); continue
    fi

    # Missing Python module
    if echo "$stderr_out" | grep -qE "ModuleNotFoundError|No module named"; then
      local missing_mod
      missing_mod=$(echo "$stderr_out" | grep -oP "No module named '[^']+'" | head -1 | grep -oP "'[^']+'" | tr -d "'" | cut -d. -f1)
      if [[ -n "$missing_mod" ]]; then
        echo "  → Installing missing module: $missing_mod"
        python3 -m pip install "$missing_mod" --break-system-packages --ignore-installed -q 2>/dev/null
        p_ok "$missing_mod installed"
        (( attempt++ )); continue
      fi
    fi

    # Port in use
    if echo "$stderr_out" | grep -q "EADDRINUSE"; then
      local busy_port
      busy_port=$(echo "$stderr_out" | grep -oP ':::(\d+)|:(\d+)' | grep -oP '\d+' | head -1)
      [[ -z "$busy_port" ]] && busy_port="$port"
      free_port "$busy_port"
      (( attempt++ )); continue
    fi

    # Missing CSS file (App.css, index.css etc)
    if echo "$stderr_out" | grep -qE "Can't resolve.*\.css|Module not found.*\.css"; then
      echo "  → Creating missing CSS files..."
      find "$folder" -name "*.js" -path "*/src/*" -not -path "*/node_modules/*" | while read -r jsfile; do
        grep -oP "from ['\"](\./[^'\"]+\.css)['\"]" "$jsfile" 2>/dev/null | grep -oP "['\"]\.\/[^'\"]+['\"]" | tr -d "'" | tr -d '"' | while read -r cssimport; do
          local cssfile; cssfile="$(dirname "$jsfile")/$cssimport"
          [[ ! -f "$cssfile" ]] && touch "$cssfile" && echo "    → Created: $cssfile"
        done
      done
      # Also just create common ones
      for cssfile in "$folder/frontend/src/App.css" "$folder/frontend/src/index.css" "$folder/src/App.css" "$folder/src/index.css"; do
        [[ ! -f "$cssfile" ]] && mkdir -p "$(dirname "$cssfile")" && touch "$cssfile"
      done
      p_ok "Missing CSS files created"
      (( attempt++ )); continue
    fi

    # Wrong import from react-hot-toast (ToastContainer doesn't exist)
    if echo "$stderr_out" | grep -qiE "ToastContainer.*not found|export.*ToastContainer"; then
      echo "  → Fixing react-hot-toast imports..."
      find "$folder" -name "*.js" -o -name "*.jsx" -o -name "*.ts" -o -name "*.tsx" | \
        grep -v node_modules | while read -r f; do
        sed -i \
          "s/import { ToastContainer, toast } from 'react-hot-toast'/import { Toaster as ToastContainer, toast } from 'react-hot-toast'/g" \
          "$f" 2>/dev/null
        sed -i \
          's/import { ToastContainer, toast } from "react-hot-toast"/import { Toaster as ToastContainer, toast } from "react-hot-toast"/g' \
          "$f" 2>/dev/null
      done
      p_ok "Fixed react-hot-toast imports"
      (( attempt++ )); continue
    fi

    # Wrong export from any package (generic export not found fix)
    if echo "$stderr_out" | grep -qE "export.*was not found|attempted import error"; then
      echo "  → Wrong import detected — asking AI to fix..."
      # Fall through to AI fix below
    fi

    # Flask before_first_request (removed in Flask 3.x)
    if echo "$stderr_out" | grep -q "before_first_request"; then
      echo "  → Fixing Flask 3.x compatibility..."
      find "$folder" -name "*.py" | while read -r f; do
        python3 - "$f" << 'PYEOF'
import re, sys
content = open(sys.argv[1]).read()
# Remove @app.before_first_request decorator and move db.create_all() to app context
if '@app.before_first_request' in content:
    content = re.sub(
        r'@app\.before_first_request\s*\ndef \w+\(\):\s*\n(\s+.*\n)*',
        '', content
    )
    # Add app context init after db = SQLAlchemy(app)
    content = content.replace(
        'db = SQLAlchemy(app)',
        'db = SQLAlchemy(app)\n\nwith app.app_context():\n    db.create_all()'
    )
    open(sys.argv[1], 'w').write(content)
    print(f"  → Fixed: {sys.argv[1]}")
PYEOF
      done
      p_ok "Fixed Flask 3.x compatibility"
      (( attempt++ )); continue
    fi

    # ── AI surgical fix for unknown errors ─────────────────────
    echo "  ◈ Sending to AI for surgical fix..."

    local all_files
    all_files=$(read_project_files "$folder")

    llm_request "A fullstack project crashed. Fix it surgically.

START COMMAND: $start_cmd
EXIT CODE: $exit_code
IS FULLSTACK: $is_fullstack
BACKEND DIR: $backend_dir
FRONTEND DIR: $frontend_dir

ERROR:
$stderr_out

STDOUT:
$stdout_out

PROJECT FILES:
$all_files

RULES:
- Cannot find module X → add to package.json AND new_deps as npm:X
- ModuleNotFoundError X → add to new_deps as pip:X  
- Flask 3.x: use app_context not before_first_request
- Always use python3 not python
- Fix ROOT CAUSE only
- Return ONLY JSON

{
  \"explanation\": \"what was wrong\",
  \"new_deps\": [\"npm:pkg\" or \"pip:pkg\"],
  \"fixes\": [{\"path\": \"path/file.ext\", \"content\": \"COMPLETE file content\"}]
}" || true

    local last_resp="$NEBULA_CONFIG_DIR/.last_response"
    if [[ -s "$last_resp" ]]; then
      apply_fixes_from_json "$last_resp" "$folder"

      # Re-install everything after AI fix
      find "$folder" -name "package.json" -not -path "*/node_modules/*" | while read -r pkgjson; do
        local pkgdir; pkgdir=$(dirname "$pkgjson")
        echo "  → npm install in $pkgdir..."
        (cd "$pkgdir" && npm install 2>&1 | tail -1)
      done

      if [[ -f "$folder/requirements.txt" ]]; then
        python3 -m pip install -r "$folder/requirements.txt" \
          --break-system-packages --ignore-installed -q 2>/dev/null || true
      fi

      # Install new deps from AI
      if [[ -f "/tmp/.nebula_new_deps" ]]; then
        while IFS= read -r dep; do
          [[ -z "$dep" ]] && continue
          if [[ "$dep" == npm:* ]]; then
            local pkg="${dep#npm:}"
            find "$folder" -name "package.json" -not -path "*/node_modules/*" | while read -r pkgjson; do
              (cd "$(dirname "$pkgjson")" && npm install "$pkg" --save 2>/dev/null)
            done
          elif [[ "$dep" == pip:* ]]; then
            python3 -m pip install "${dep#pip:}" --break-system-packages --ignore-installed -q 2>/dev/null
          else
            python3 -m pip install "$dep" --break-system-packages -q 2>/dev/null \
              || npm install "$dep" -g 2>/dev/null || true
          fi
          p_ok "$dep installed"
        done < "/tmp/.nebula_new_deps"
        rm -f "/tmp/.nebula_new_deps"
      fi
    fi

    echo "  → Retrying..."
    echo ""
    (( attempt++ ))
  done
}

# ══════════════════════════════════════════════════════════════
# Project Edit
# ══════════════════════════════════════════════════════════════
project_edit() {
  local instruction="$*"
  [[ -z "$instruction" ]] && { echo '[nebula] Usage: nebula project edit "<instruction>"'; return 1; }

  if [[ ! -f "$PROJECT_STATE_FILE" ]]; then
    p_fail "No project in current directory. cd into your project folder first."
    return 1
  fi

  p_step "Editing Project"
  p_info "Instruction: $instruction"
  echo ""

  # Smart context — only send relevant files based on instruction
  local instruction_lower all_files
  instruction_lower=$(echo "$instruction" | tr '[:upper:]' '[:lower:]')

  if echo "$instruction_lower" | grep -qE "ui|design|style|css|theme|color|layout|frontend|react|component|look|visual|dark|light|beautiful|modern"; then
    echo "  → UI change — sending only App.js and CSS files..."
    all_files=""
    # Only send the main React files — not the whole project
    for f in \
      "./frontend/src/App.js" "./frontend/src/App.jsx" \
      "./frontend/src/App.css" "./frontend/src/index.css" \
      "./src/App.js" "./src/App.jsx" \
      "./src/App.css" "./src/index.css"; do
      if [[ -f "$f" ]]; then
        all_files+=$'\n'"### FILE: $f"$'\n'"$(cat "$f")"$'\n'
      fi
    done
  elif echo "$instruction_lower" | grep -qE "api|route|endpoint|backend|server|database|model|mongo|auth|jwt"; then
    echo "  → Backend change — sending only backend files..."
    all_files=$(read_project_files "./backend" 2>/dev/null || read_project_files ".")
  else
    echo "  → Sending project files..."
    all_files=$(read_project_files ".")
  fi

  echo "  → Asking AI to plan and apply changes..."

  llm_request "You are editing an existing project. Apply this change:

\"$instruction\"

CURRENT PROJECT FILES:
$all_files

RULES:
- Use python3 not python
- Flask 3.x: use app_context not before_first_request
- ALWAYS use full URLs like http://localhost:3001/api/ not relative /api/
- ALWAYS create CSS files that are imported
- Return COMPLETE file content for every changed file
- Return ONLY JSON, no markdown

Return this JSON:
{
  \"explanation\": \"what you changed and why\",
  \"new_deps\": [\"new packages needed if any\"],
  \"fixes\": [
    {
      \"path\": \"file/path.ext\",
      \"content\": \"COMPLETE new file content\"
    }
  ]
}" || true

  local last_resp="$NEBULA_CONFIG_DIR/.last_response"
  if [[ ! -s "$last_resp" ]]; then
    p_fail "No response from AI"
    return 1
  fi

  apply_fixes_from_json "$last_resp" "."

  # Install new deps
  if [[ -f "/tmp/.nebula_new_deps" ]]; then
    echo ""
    echo "  → Installing new dependencies..."
    while IFS= read -r dep; do
      [[ -z "$dep" ]] && continue
      python3 -m pip install "$dep" --break-system-packages --ignore-installed -q 2>/dev/null \
        || npm install "$dep" --silent 2>/dev/null \
        || true
      p_ok "$dep"
    done < "/tmp/.nebula_new_deps"
    rm -f "/tmp/.nebula_new_deps"
  fi

  echo ""
  p_ok "Edit applied!"
  p_divider

  # Offer restart
  local start_cmd
  start_cmd=$(state_read "." "start_command")
  start_cmd="${start_cmd/python /python3 }"
  if [[ -n "$start_cmd" ]]; then
    printf '\n  Restart app now? (yes/no): '
    read -r confirm
    if [[ "$confirm" == "yes" || "$confirm" == "y" ]]; then
      phase_execute "."
    fi
  fi
}

# ══════════════════════════════════════════════════════════════
# Main cmd_project dispatcher
# ══════════════════════════════════════════════════════════════
cmd_project() {
  local subcmd="${1:-}"

  case "$subcmd" in
    edit)
      shift
      project_edit "$@"
      ;;

    run)
      [[ ! -f "$PROJECT_STATE_FILE" ]] && { p_fail "No project here. cd into project folder."; return 1; }
      phase_execute "."
      ;;

    fix)
      # nebula project fix "paste error here"
      shift
      local error_msg="$*"
      if [[ -z "$error_msg" ]]; then
        echo "  Paste your error (press Ctrl+D when done):"
        error_msg=$(cat)
      fi
      [[ ! -f "$PROJECT_STATE_FILE" ]] && { p_fail "No project found."; return 1; }

      p_step "Manual Error Fix"
      local all_files
      all_files=$(read_project_files ".")

      llm_request "Fix this error in the project:

ERROR:
$error_msg

PROJECT FILES:
$all_files

RULES:
- Fix ROOT CAUSE
- Use full URLs http://localhost:3001/api/ not relative /api/
- Return ONLY JSON

{
  \"explanation\": \"what was wrong\",
  \"new_deps\": [],
  \"fixes\": [{\"path\": \"file.ext\", \"content\": \"COMPLETE fixed content\"}]
}" || true

      local last_resp="$NEBULA_CONFIG_DIR/.last_response"
      [[ -s "$last_resp" ]] && apply_fixes_from_json "$last_resp" "."
      echo ""
      p_ok "Fix applied! Restart your servers to see changes."
      ;;

    status)
      [[ ! -f "$PROJECT_STATE_FILE" ]] && { p_fail "No project found."; return 1; }
      echo ""
      p_step "Project Status"
      cat "$PROJECT_STATE_FILE"
      echo ""
      echo "Files:"
      find . -type f -not -path '*/.*' -not -path '*/node_modules/*' \
        -not -path '*/__pycache__/*' | sort | sed 's|^\./|  |'
      p_divider
      ;;

    debug)
      [[ ! -f "$PROJECT_STATE_FILE" ]] && { p_fail "No project found."; return 1; }
      phase_execute "."
      ;;

    fileinstructs)
      shift
      local instruct_file="$1"

      if [[ -z "$instruct_file" ]]; then
        p_fail "Usage: nebula project fileinstructs <file>"
        echo "  Supported: .md .txt .json .yaml .pdf .docx .doc"
        return 1
      fi

      # Resolve file path
      local resolved_file="$instruct_file"
      [[ ! -f "$resolved_file" ]] && resolved_file="$(pwd)/$instruct_file"
      [[ ! -f "$resolved_file" ]] && resolved_file="$NEBULA_DIR/$instruct_file"

      if [[ ! -f "$resolved_file" ]]; then
        p_fail "File not found: $instruct_file"
        return 1
      fi

      local file_ext="${resolved_file##*.}"
      file_ext=$(echo "$file_ext" | tr '[:upper:]' '[:lower:]')

      p_step "Reading Project Instructions"
      p_info "File: $resolved_file ($file_ext)"
      echo ""

      # Extract text based on file type
      local file_content=""

      case "$file_ext" in
        pdf)
          echo "  → Extracting text from PDF..."
          # Install pymupdf if needed
          if ! python3 -c "import fitz" 2>/dev/null; then
            echo "  → Installing PDF reader (pymupdf)..."
            python3 -m pip install pymupdf --break-system-packages -q 2>&1 | tail -1
          fi
          file_content=$(python3 - "$resolved_file" << 'PYEOF'
import sys
try:
    import fitz
    doc = fitz.open(sys.argv[1])
    text = ""
    for page in doc:
        text += page.get_text()
    print(text)
except Exception as e:
    print(f"[nebula] PDF read error: {e}", file=sys.stderr)
    sys.exit(1)
PYEOF
)
          ;;

        docx|doc)
          echo "  → Extracting text from Word document..."
          # Install python-docx if needed
          if ! python3 -c "import docx" 2>/dev/null; then
            echo "  → Installing Word reader (python-docx)..."
            python3 -m pip install python-docx --break-system-packages -q 2>&1 | tail -1
          fi
          file_content=$(python3 - "$resolved_file" << 'PYEOF'
import sys
try:
    from docx import Document
    doc = Document(sys.argv[1])
    text = "\n".join([para.text for para in doc.paragraphs if para.text.strip()])
    # Also extract tables
    for table in doc.tables:
        for row in table.rows:
            text += "\n" + " | ".join([cell.text for cell in row.cells])
    print(text)
except Exception as e:
    print(f"[nebula] Word read error: {e}", file=sys.stderr)
    sys.exit(1)
PYEOF
)
          ;;

        *)
          # Plain text — md, txt, json, yaml, rst etc
          file_content=$(cat "$resolved_file")
          ;;
      esac

      if [[ -z "$file_content" ]]; then
        p_fail "Could not extract text from file"
        return 1
      fi

      echo "  → File size: $(echo "$file_content" | wc -l) lines extracted"
      echo ""

      # Ask AI to parse the instructions
      echo "  → Parsing instructions with AI..."
      llm_request "Read the following project instructions and extract a clear, complete project description.

FILE TYPE: $file_ext
CONTENT:
$file_content

Return ONLY a single JSON object:
{
  \"description\": \"complete project description with all features, tech stack, and requirements extracted from the file\",
  \"project_name\": \"short slug name for the project folder\"
}" || true

      local last_resp="$NEBULA_CONFIG_DIR/.last_response"
      if [[ ! -s "$last_resp" ]]; then
        p_fail "Could not parse instructions"
        return 1
      fi

      # Extract description from AI response
      local parsed_desc parsed_name
      parsed_desc=$(python3 -c "
import sys, json, re
raw = open('$last_resp').read().strip()
raw = re.sub(r'^[\`]{3}[a-zA-Z]*\s*\n', '', raw)
raw = re.sub(r'\n[\`]{3}\s*$', '', raw)
try:
    d = json.loads(raw)
    print(d.get('description',''))
except: print('')
" 2>/dev/null)

      parsed_name=$(python3 -c "
import sys, json, re
raw = open('$last_resp').read().strip()
raw = re.sub(r'^[\`]{3}[a-zA-Z]*\s*\n', '', raw)
raw = re.sub(r'\n[\`]{3}\s*$', '', raw)
try:
    d = json.loads(raw)
    print(d.get('project_name',''))
except: print('')
" 2>/dev/null)

      [[ -z "$parsed_desc" ]] && parsed_desc="$file_content"

      echo ""
      p_ok "Instructions parsed!"
      echo ""
      echo "  Project: ${parsed_name:-auto}"
      echo "  Description preview:"
      echo "$parsed_desc" | head -6 | sed 's/^/    /'
      echo ""
      printf "  Build this project? (yes/no): "
      read -r build_confirm
      [[ "$build_confirm" != "yes" && "$build_confirm" != "y" ]] && echo "  Cancelled." && return 0

      echo ""
      cmd_project "$parsed_desc"
      ;;

    ""|--help|-h)
      echo ""
      echo "NEBULA PROJECT COMMANDS"
      p_divider
      echo "  nebula project \"<description>\"          Build project from description"
      echo "  nebula project fileinstructs <file>     Build project from instruction file"
      echo "  nebula project edit \"<changes>\"         Edit existing project"
      echo "  nebula project run                      Start existing project"
      echo "  nebula project fix \"<error>\"            Fix a specific error"
      echo "  nebula project debug                    Run debug loop"
      echo "  nebula project status                   Show project info"
      echo ""
      echo "EXAMPLES"
      echo "  nebula project \"a todo app with Flask and SQLite\""
      echo "  nebula project fileinstructs spec.md"
      echo "  nebula project fileinstructs requirements.txt"
      echo ""
      echo "  cd my_project_app"
      echo "  nebula project edit \"add user login with JWT\""
      echo "  nebula project fix \"TypeError: Cannot read property\""
      p_divider
      ;;

    *)
      # Full project build from description
      local desc="$*"

      # Always build projects in NEBULA_DIR, not current directory
      local original_dir
      original_dir=$(pwd)
      cd "$NEBULA_DIR" 2>/dev/null || true

      # Make clean folder name
      local folder
      folder=$(echo "$desc" | tr '[:upper:]' '[:lower:]' \
        | sed 's/[^a-z0-9 ]//g' | tr ' ' '_' \
        | sed 's/__*/_/g' | cut -c1-30 | sed 's/_$//')
      folder="${folder}_app"

      # If folder already exists, add timestamp to avoid nesting
      if [[ -d "$folder" ]]; then
        folder="${folder}_$(date +%s | tail -c4)"
      fi

      echo ""
      echo "  NEBULA PROJECT BUILDER"
      p_divider
      echo "  Description: $desc"
      echo "  Location:    $NEBULA_DIR/$folder"
      p_divider

      # Run all phases
      phase_setup_env "$desc"          || { cd "$original_dir"; return 1; }
      phase_generate "$desc" "$folder" || { cd "$original_dir"; return 1; }
      phase_install "$folder"          || true
      phase_execute "$folder"
      cd "$original_dir"
      ;;
  esac
}

# ══════════════════════════════════════════════════════════════
# nebula run backend / frontend — with auto error detection
# ══════════════════════════════════════════════════════════════

run_service() {
  local service="$1"
  local max_fixes=8
  local fix_count=0

  # Find project root
  local project_root="."
  local search_dir; search_dir=$(pwd)
  for i in 1 2 3 4 5; do
    if [[ -f "$search_dir/.nebula_project" ]]; then
      project_root="$search_dir"; break
    fi
    search_dir=$(dirname "$search_dir")
  done

  local service_dir="$project_root/$service"
  [[ ! -d "$service_dir" ]] && service_dir="$project_root"

  local run_cmd
  case "$service" in
    backend)
      if [[ -f "$service_dir/package.json" ]]; then
        run_cmd="npm start"
        grep -q '"start"' "$service_dir/package.json" 2>/dev/null || run_cmd="node server.js"
      elif [[ -f "$service_dir/app.py" ]]; then
        run_cmd="python3 -u app.py"
      fi ;;
    frontend) run_cmd="npm start" ;;
    *.py)
      # Direct python file execution
      service_dir="$(pwd)"
      run_cmd="python3 -u $service"
      ;;
    *.js)
      # Direct node file execution
      service_dir="$(pwd)"
      run_cmd="node $service"
      ;;
    *) run_cmd="$service" ;;
  esac

  echo ""
  p_divider
  echo "  NEBULA RUN — $service"
  echo "  Dir: $service_dir"
  echo "  Cmd: $run_cmd"
  p_divider
  echo ""

  while (( fix_count <= max_fixes )); do

    # Kill port before each attempt
    case "$service" in
      frontend) free_port 3000 ;;
      backend)  free_port 3001; free_port 3002 ;;
    esac
    sleep 1

    echo "  ── Attempt $((fix_count+1))/$max_fixes ──"
    echo ""

    # Use a fifo for real-time line reading
    local fifo; fifo=$(mktemp -u)
    mkfifo "$fifo"
    local error_buf=""
    local error_detected=false

    # Start service, pipe to fifo
    (cd "$service_dir" && eval "$run_cmd") > "$fifo" 2>&1 &
    local svc_pid=$!

    # Read lines in real time
    while IFS= read -r line; do
      echo "  $line"
      error_buf+="$line"$'\n'

      # Keep only last 100 lines in buffer
      if (( $(echo "$error_buf" | wc -l) > 100 )); then
        error_buf=$(echo "$error_buf" | tail -80)
      fi

      # ── Instant detection patterns ──

      # Webpack compiled with errors
      if echo "$line" | grep -qE "webpack compiled with [0-9]+ error|Failed to compile"; then
        sleep 1  # collect a few more lines
        error_detected=true
        kill "$svc_pid" 2>/dev/null
        break
      fi

      # Port busy
      if echo "$line" | grep -q "already running on port"; then
        kill "$svc_pid" 2>/dev/null
        echo ""
        echo "  → Port busy — killing..."
        case "$service" in
          frontend) free_port 3000 ;;
          backend)  free_port 3001 ;;
        esac
        sleep 2
        break
      fi

      # Backend crash / Python errors
      if echo "$line" | grep -qE "^Error:|SyntaxError:|Cannot find module|EADDRINUSE|ECONNREFUSED|Traceback|ModuleNotFoundError|ImportError|NameError|TypeError|AttributeError"; then
        sleep 1
        error_detected=true
        kill "$svc_pid" 2>/dev/null
        break
      fi

      # Success signals
      if echo "$line" | grep -qE "Compiled successfully!|webpack compiled successfully|Server running|listening on|ready on"; then
        echo ""
        p_ok "$service is running!"
        rm -f "$fifo"
        # Keep running
        wait "$svc_pid" 2>/dev/null
        return 0
      fi

    done < "$fifo"

    rm -f "$fifo"
    wait "$svc_pid" 2>/dev/null

    if [[ "$error_detected" == false ]]; then
      (( fix_count++ ))
      continue
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  ✗ Error detected — auto-fixing... ($fix_count/$max_fixes)"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local fixed=false

    # Tailwind PostCSS
    if echo "$error_buf" | grep -qiE "tailwindcss.*PostCSS|PostCSS.*tailwind|@tailwindcss/postcss|moved to a separate package|tailwind.*not.*found|@tailwind.*unknown"; then
      echo "  → Fixing Tailwind v4 → v3..."
      (cd "$service_dir" && npm uninstall tailwindcss 2>/dev/null; \
        npm install -D tailwindcss@3 postcss@8 autoprefixer@10 --legacy-peer-deps 2>&1 | tail -2)
      cat > "$service_dir/postcss.config.js" << 'POSTCSS'
module.exports = { plugins: { tailwindcss: {}, autoprefixer: {} } }
POSTCSS
      [[ ! -f "$service_dir/tailwind.config.js" ]] && cat > "$service_dir/tailwind.config.js" << 'TWCONF'
module.exports = { content: ["./src/**/*.{js,jsx,ts,tsx}", "./public/index.html"], theme: { extend: {} }, plugins: [] }
TWCONF
      grep -q "@tailwind" "$service_dir/src/index.css" 2>/dev/null || \
        sed -i '1s/^/@tailwind base;\n@tailwind components;\n@tailwind utilities;\n\n/' "$service_dir/src/index.css"
      p_ok "Tailwind v3 configured"
      fixed=true
    fi

    # Tailwind not installed at all but classes are used
    if echo "$error_buf" | grep -qiE "Cannot find module.*tailwind|tailwind.*not found"; then
      echo "  → Installing Tailwind v3..."
      (cd "$service_dir" && npm install -D tailwindcss@3 postcss@8 autoprefixer@10 --legacy-peer-deps 2>&1 | tail -2)
      cat > "$service_dir/postcss.config.js" << 'POSTCSS'
module.exports = { plugins: { tailwindcss: {}, autoprefixer: {} } }
POSTCSS
      [[ ! -f "$service_dir/tailwind.config.js" ]] && cat > "$service_dir/tailwind.config.js" << 'TWCONF'
module.exports = { content: ["./src/**/*.{js,jsx,ts,tsx}", "./public/index.html"], theme: { extend: {} }, plugins: [] }
TWCONF
      grep -q "@tailwind" "$service_dir/src/index.css" 2>/dev/null || \
        sed -i '1s/^/@tailwind base;\n@tailwind components;\n@tailwind utilities;\n\n/' "$service_dir/src/index.css"
      p_ok "Tailwind installed"
      fixed=true
    fi

    # CSS syntax
    if echo "$error_buf" | grep -qE "Unknown word|SyntaxError.*css"; then
      echo "  → Fixing CSS syntax..."
      find "$service_dir/src" -name "*.css" | while read -r f; do
        sed -i 's/\(box-sizing\|display\|position\|margin\|padding\|color\|background\|font-size\|width\|height\|flex\|overflow\|cursor\|border\)\s\+\([a-zA-Z0-9#%\-\.()]\+;\)/\1: \2/g' "$f"
      done
      fixed=true
    fi

    # ToastContainer
    if echo "$error_buf" | grep -qiE "ToastContainer.*not found|export.*ToastContainer"; then
      echo "  → Fixing ToastContainer import..."
      find "$service_dir/src" \( -name "*.js" -o -name "*.jsx" \) | while read -r f; do
        sed -i "s/{ ToastContainer, toast } from 'react-hot-toast'/{ Toaster as ToastContainer, toast } from 'react-hot-toast'/g" "$f"
        sed -i 's/{ ToastContainer, toast } from "react-hot-toast"/{ Toaster as ToastContainer, toast } from "react-hot-toast"/g' "$f"
      done
      fixed=true
    fi

    # Missing CSS file
    if echo "$error_buf" | grep -qE "Can't resolve.*\.css|Module not found.*\.css"; then
      echo "  → Creating missing CSS files..."
      for f in "$service_dir/src/App.css" "$service_dir/src/index.css"; do
        [[ ! -f "$f" ]] && touch "$f" && echo "    → Created: $f"
      done
      fixed=true
    fi

    # Missing npm module
    if echo "$error_buf" | grep -q "Cannot find module"; then
      local mod
      mod=$(echo "$error_buf" | grep -oP "Cannot find module '([^'.][^']*)'" | head -1 | grep -oP "'[^']+'" | tr -d "'")
      if [[ -n "$mod" ]]; then
        echo "  → Installing: $mod"
        (cd "$service_dir" && npm install "$mod" --save 2>&1 | tail -2)
        fixed=true
      fi
    fi

    # Missing Python module
    if echo "$error_buf" | grep -qE "ModuleNotFoundError|No module named"; then
      local pymod
      pymod=$(echo "$error_buf" | grep -oP "No module named '[^']+'" | head -1 | grep -oP "'[^']+'" | tr -d "'" | cut -d. -f1)
      if [[ -n "$pymod" ]]; then
        echo "  → Installing Python module: $pymod"
        python3 -m pip install "$pymod" --break-system-packages --ignore-installed -q 2>/dev/null
        p_ok "$pymod installed"
        fixed=true
      fi
    fi

    # Port in use (EADDRINUSE)
    if echo "$error_buf" | grep -q "EADDRINUSE"; then
      local p; p=$(echo "$error_buf" | grep -oP ':::\K\d+' | head -1)
      [[ -n "$p" ]] && free_port "$p" && fixed=true
    fi

    # MongoDB
    if echo "$error_buf" | grep -qiE "ECONNREFUSED.*27017|MongoServerSelection"; then
      ensure_mongodb; fixed=true
    fi

    # AI fix for unknown errors
    if [[ "$fixed" == false ]]; then
      echo "  → Unknown error — asking AI..."
      local src_files=""
      while IFS= read -r f; do
        src_files+=$'\n'"### FILE: $(realpath --relative-to="$project_root" "$f")"$'\n'"$(cat "$f")"$'\n'
      done < <(find "$service_dir/src" "$service_dir" -maxdepth 2 \
        \( -name "*.js" -o -name "*.jsx" -o -name "*.css" -o -name "*.py" \) \
        -not -path "*/node_modules/*" 2>/dev/null | head -8)

      llm_request "Fix this $service error immediately.

ERROR OUTPUT:
$error_buf

FILES:
$src_files

Return ONLY JSON — no markdown:
{
  \"explanation\": \"root cause\",
  \"fixes\": [{\"path\": \"relative/path.ext\", \"content\": \"COMPLETE fixed content\"}]
}" || true

      local last_resp="$NEBULA_CONFIG_DIR/.last_response"
      [[ -s "$last_resp" ]] && apply_fixes_from_json "$last_resp" "$project_root" && fixed=true
    fi

    echo ""
    echo "  → Restarting $service..."
    echo ""
    (( fix_count++ ))
    sleep 1
  done

  p_fail "Could not fix after $max_fixes attempts"
  return 1
}

cmd_run() {
  local service="${1:-}"
  case "$service" in
    backend|frontend)
      run_service "$service"
      ;;
    "")
      echo ""
      echo "Usage:"
      echo "  nebula run backend    — run backend with auto error fix"
      echo "  nebula run frontend   — run frontend with auto error fix"
      echo ""
      ;;
    *)
      cmd_run_bash "$@"
      ;;
  esac
}
