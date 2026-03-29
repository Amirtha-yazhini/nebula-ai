#!/usr/bin/env bash
# Nebula - File Tools

tool_read_file() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    echo "[nebula] File not found: $file" >&2
    return 1
  fi
  awk '{printf "%4d | %s\n", NR, $0}' "$file"
}

tool_write_file() {
  local file="$1" content="$2"
  mkdir -p "$(dirname "$file")"
  printf '%s' "$content" > "$file"
  echo "[nebula] Written: $file"
}

tool_list_files() {
  local dir="${1:-.}" depth="${2:-3}"
  find "$dir" -maxdepth "$depth" \
    -not -path '*/.*' \
    -not -path '*/node_modules/*' \
    -not -path '*/__pycache__/*' \
    -not -path '*/venv/*' \
    -not -path '*/.git/*' \
    -type f | sed "s|^$dir/\?||" | sort
}

tool_search_files() {
  local query="$1" dir="${2:-.}"
  grep -rn -i "$query" "$dir" \
    --exclude-dir=".git" \
    --exclude-dir="node_modules" \
    --exclude-dir="__pycache__" \
    2>/dev/null | head -50
}

tool_map_project() {
  local dir="${1:-.}"
  echo "Project: $(realpath "$dir")"
  echo ""
  find "$dir" -maxdepth 4 \
    -not -path '*/.*' \
    -not -path '*/node_modules/*' \
    -not -path '*/__pycache__/*' \
    -not -path '*/venv/*' \
    | sort \
    | awk -F/ '{
        depth = NF - 1
        name = $NF
        indent = ""
        for (i = 0; i < depth; i++) indent = indent "  "
        if (name != "") print indent name
      }'
}

# ── Extract code from LLM response and save to file ───────────
tool_extract_and_save() {
  local response_file="$1" outfile="$2"

  if [[ ! -f "$response_file" ]]; then
    echo "[nebula] No response found." >&2
    return 1
  fi

  python3 - "$response_file" "$outfile" << 'PYEOF'
import sys, re, os

response_file = sys.argv[1]
outfile       = sys.argv[2]

with open(response_file) as f:
    text = f.read()

# Try to extract first code block
pattern = r'```(?:[a-zA-Z0-9_+-]*)?\n(.*?)```'
matches = re.findall(pattern, text, re.DOTALL)

if matches:
    # Use the longest code block (most likely the main code)
    code = max(matches, key=len).strip()
else:
    # No code block found - use full response stripped of markdown
    code = re.sub(r'```[a-zA-Z0-9_+-]*', '', text)
    code = code.strip()

with open(outfile, 'w') as f:
    f.write(code + '\n')

print(f'[nebula] Saved {len(code.splitlines())} lines to {outfile}')
PYEOF
}

# ── Detect language and validate syntax ───────────────────────
tool_validate_syntax() {
  local file="$1"
  local ext="${file##*.}"

  case "$ext" in
    py)
      python3 -m py_compile "$file" 2>&1 && echo "[nebula] ✓ Python syntax OK" || echo "[nebula] ✗ Syntax error in $file"
      ;;
    js|ts)
      if command -v node &>/dev/null; then
        node --check "$file" 2>&1 && echo "[nebula] ✓ JS syntax OK" || echo "[nebula] ✗ Syntax error"
      fi
      ;;
    sh|bash)
      bash -n "$file" 2>&1 && echo "[nebula] ✓ Shell syntax OK" || echo "[nebula] ✗ Syntax error"
      ;;
    *)
      echo "[nebula] No syntax checker for .$ext files"
      ;;
  esac
}
