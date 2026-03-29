#!/usr/bin/env bash
# Nebula - Bash Tools + Universal Installer

DANGEROUS_PATTERNS=(
  "rm -rf /"
  "rm -rf ~"
  "mkfs"
  ":(){:|:&}"
  "dd if=/dev/zero"
  "> /dev/sd"
  "chmod -R 777 /"
)

tool_is_dangerous() {
  local cmd="$1"
  for pattern in "${DANGEROUS_PATTERNS[@]}"; do
    [[ "$cmd" == *"$pattern"* ]] && { echo "[nebula] Blocked: $pattern" >&2; return 0; }
  done
  return 1
}

tool_run_command() {
  local cmd="$1"
  tool_is_dangerous "$cmd" && return 1
  echo "[nebula] $ $cmd"
  divider
  eval "$cmd"
  local code=$?
  divider
  [[ $code -ne 0 ]] && echo "[nebula] Exit: $code"
  return $code
}

# ── Universal smart installer ──────────────────────────────────
# Detects OS and installs anything: pip packages, npm, apt, brew, etc.

nebula_detect_os() {
  if [[ -f /etc/debian_version ]] || grep -qi debian /etc/os-release 2>/dev/null; then
    echo "debian"
  elif [[ -f /etc/redhat-release ]] || grep -qi fedora /etc/os-release 2>/dev/null; then
    echo "redhat"
  elif [[ "$(uname)" == "Darwin" ]]; then
    echo "macos"
  else
    echo "unknown"
  fi
}

nebula_ensure_tool() {
  local tool="$1"
  command -v "$tool" &>/dev/null && return 0

  echo "[nebula] '$tool' not found — installing..."
  local os
  os=$(nebula_detect_os)

  case "$tool" in
    python3|python)
      case "$os" in
        debian) apt-get install -y python3 python3-pip python3-full 2>/dev/null ;;
        redhat) dnf install -y python3 pip 2>/dev/null ;;
        macos)  brew install python3 2>/dev/null ;;
      esac ;;

    pip3|pip)
      case "$os" in
        debian) apt-get install -y python3-pip 2>/dev/null ;;
        redhat) dnf install -y python3-pip 2>/dev/null ;;
        macos)  brew install python3 2>/dev/null ;;
      esac ;;

    node|nodejs)
      case "$os" in
        debian)
          curl -fsSL https://deb.nodesource.com/setup_lts.x | bash - 2>/dev/null
          apt-get install -y nodejs 2>/dev/null ;;
        redhat) dnf install -y nodejs 2>/dev/null ;;
        macos)  brew install node 2>/dev/null ;;
      esac ;;

    npm)
      nebula_ensure_tool node ;;

    go|golang)
      case "$os" in
        debian) apt-get install -y golang 2>/dev/null ;;
        redhat) dnf install -y golang 2>/dev/null ;;
        macos)  brew install go 2>/dev/null ;;
      esac ;;

    rust|cargo|rustc)
      curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y 2>/dev/null
      source "$HOME/.cargo/env" 2>/dev/null ;;

    ruby|gem)
      case "$os" in
        debian) apt-get install -y ruby-full 2>/dev/null ;;
        redhat) dnf install -y ruby 2>/dev/null ;;
        macos)  brew install ruby 2>/dev/null ;;
      esac ;;

    git)
      case "$os" in
        debian) apt-get install -y git 2>/dev/null ;;
        redhat) dnf install -y git 2>/dev/null ;;
        macos)  brew install git 2>/dev/null ;;
      esac ;;

    curl|wget)
      case "$os" in
        debian) apt-get install -y "$tool" 2>/dev/null ;;
        redhat) dnf install -y "$tool" 2>/dev/null ;;
        macos)  brew install "$tool" 2>/dev/null ;;
      esac ;;

    docker)
      case "$os" in
        debian)
          apt-get install -y docker.io 2>/dev/null
          systemctl start docker 2>/dev/null ;;
        macos) echo "[nebula] Install Docker Desktop from https://docker.com" ;;
      esac ;;

    *)
      # Generic apt/brew fallback
      case "$os" in
        debian) apt-get install -y "$tool" 2>/dev/null ;;
        redhat) dnf install -y "$tool" 2>/dev/null ;;
        macos)  brew install "$tool" 2>/dev/null ;;
      esac ;;
  esac

  if command -v "$tool" &>/dev/null; then
    echo "[nebula] ✓ $tool installed"
    return 0
  else
    echo "[nebula] ✗ Could not install $tool" >&2
    return 1
  fi
}

nebula_pip_install() {
  local pkg="$1"
  nebula_ensure_tool pip3
  pip3 install "$pkg" -q --break-system-packages 2>/dev/null \
    || pip3 install "$pkg" -q 2>/dev/null \
    || python3 -m pip install "$pkg" -q --break-system-packages 2>/dev/null
}

nebula_npm_install() {
  local pkg="$1" global="${2:-}"
  nebula_ensure_tool npm
  if [[ "$global" == "-g" ]]; then
    npm install -g "$pkg" -q 2>/dev/null
  else
    npm install "$pkg" -q 2>/dev/null
  fi
}

nebula_apt_install() {
  local pkg="$1"
  apt-get install -y "$pkg" 2>/dev/null \
    || { apt-get update -qq 2>/dev/null && apt-get install -y "$pkg" 2>/dev/null; }
}

# ── Scan and install all deps for a file ──────────────────────
nebula_autoinstall_file() {
  local file="$1"
  local ext="${file##*.}"

  case "$ext" in
    py)
      nebula_ensure_tool python3
      nebula_ensure_tool pip3

      local modules
      modules=$(python3 - "$file" << 'PYEOF'
import ast, sys, importlib.util

with open(sys.argv[1]) as f:
    source = f.read()
try:
    tree = ast.parse(source)
except:
    sys.exit(0)

imports = set()
for node in ast.walk(tree):
    if isinstance(node, ast.Import):
        for a in node.names:
            imports.add(a.name.split('.')[0])
    elif isinstance(node, ast.ImportFrom):
        if node.module:
            imports.add(node.module.split('.')[0])

stdlib = sys.stdlib_module_names if hasattr(sys,'stdlib_module_names') else set()
for m in sorted(imports):
    if m not in stdlib and not m.startswith('_'):
        if importlib.util.find_spec(m) is None:
            print(m)
PYEOF
)
      if [[ -n "$modules" ]]; then
        echo "[nebula] Installing Python modules: $modules"
        for mod in $modules; do
          nebula_pip_install "$mod" && echo "[nebula] ✓ $mod" || echo "[nebula] ✗ $mod"
        done
      fi

      # Also install from requirements.txt if present
      local dir
      dir=$(dirname "$file")
      if [[ -f "$dir/requirements.txt" ]]; then
        echo "[nebula] Found requirements.txt — installing..."
        pip3 install -r "$dir/requirements.txt" -q --break-system-packages 2>/dev/null \
          || pip3 install -r "$dir/requirements.txt" -q
      fi
      ;;

    js|ts|mjs)
      nebula_ensure_tool node
      nebula_ensure_tool npm
      local dir
      dir=$(dirname "$file")
      if [[ -f "$dir/package.json" ]]; then
        echo "[nebula] Found package.json — running npm install..."
        (cd "$dir" && npm install -q)
      else
        # Parse require/import
        local pkgs
        pkgs=$(grep -oP "require\(['\"]([^./][^'\"]*)['\"]" "$file" | grep -oP "['\"][^'\"]+['\"]" | tr -d "'" | tr -d '"' | sort -u)
        for pkg in $pkgs; do
          nebula_npm_install "$pkg"
        done
      fi
      ;;

    rb)
      nebula_ensure_tool ruby
      if [[ -f "$(dirname "$file")/Gemfile" ]]; then
        nebula_ensure_tool bundle
        (cd "$(dirname "$file")" && bundle install)
      fi
      ;;

    go)
      nebula_ensure_tool go
      local dir
      dir=$(dirname "$file")
      [[ -f "$dir/go.mod" ]] && (cd "$dir" && go mod download)
      ;;

    rs)
      nebula_ensure_tool cargo
      ;;
  esac
}

# ── Auto-install deps for entire project directory ────────────
nebula_autoinstall_project() {
  local dir="${1:-$(pwd)}"
  echo "[nebula] Scanning project for dependencies..."
  divider

  # Python
  if [[ -f "$dir/requirements.txt" ]]; then
    echo "[nebula] Installing Python requirements..."
    nebula_ensure_tool pip3
    pip3 install -r "$dir/requirements.txt" -q --break-system-packages 2>/dev/null \
      || pip3 install -r "$dir/requirements.txt" -q
    echo "[nebula] ✓ Python deps installed"
  fi

  # Node
  if [[ -f "$dir/package.json" ]]; then
    echo "[nebula] Installing Node dependencies..."
    nebula_ensure_tool npm
    (cd "$dir" && npm install -q)
    echo "[nebula] ✓ Node deps installed"
  fi

  # Go
  if [[ -f "$dir/go.mod" ]]; then
    echo "[nebula] Installing Go dependencies..."
    nebula_ensure_tool go
    (cd "$dir" && go mod download)
    echo "[nebula] ✓ Go deps installed"
  fi

  # Ruby
  if [[ -f "$dir/Gemfile" ]]; then
    echo "[nebula] Installing Ruby gems..."
    nebula_ensure_tool bundle
    (cd "$dir" && bundle install -q)
    echo "[nebula] ✓ Ruby gems installed"
  fi

  # Rust
  if [[ -f "$dir/Cargo.toml" ]]; then
    echo "[nebula] Building Rust project..."
    nebula_ensure_tool cargo
    (cd "$dir" && cargo build 2>/dev/null)
    echo "[nebula] ✓ Rust build done"
  fi

  divider
}

tool_run_tests() {
  local cwd="${1:-$(pwd)}"
  if find "$cwd" -name "test_*.py" -maxdepth 3 -quit 2>/dev/null | grep -q .; then
    nebula_ensure_tool python3
    tool_run_command "pytest -v" || tool_run_command "python3 -m pytest -v"
  elif [[ -f "$cwd/package.json" ]]; then
    nebula_ensure_tool npm
    tool_run_command "npm test"
  elif [[ -f "$cwd/Cargo.toml" ]]; then
    nebula_ensure_tool cargo
    tool_run_command "cargo test"
  elif [[ -f "$cwd/go.mod" ]]; then
    nebula_ensure_tool go
    tool_run_command "go test ./..."
  else
    echo "[nebula] No test framework detected."
  fi
}

tool_install_deps() {
  nebula_autoinstall_project "${1:-$(pwd)}"
}

tool_build() {
  local cwd="${1:-$(pwd)}"
  if [[ -f "$cwd/Makefile" ]]; then
    tool_run_command "make"
  elif [[ -f "$cwd/package.json" ]]; then
    nebula_ensure_tool npm
    tool_run_command "npm run build"
  elif [[ -f "$cwd/Cargo.toml" ]]; then
    nebula_ensure_tool cargo
    tool_run_command "cargo build --release"
  elif [[ -f "$cwd/go.mod" ]]; then
    nebula_ensure_tool go
    tool_run_command "go build ./..."
  else
    echo "[nebula] No build system detected."
  fi
}
