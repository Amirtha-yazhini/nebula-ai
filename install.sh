#!/usr/bin/env bash
set -e

NEBULA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo ""
echo "  Installing Nebula v3..."
echo ""

# Install dependencies
if ! command -v node &>/dev/null; then
  echo "  [!!] Node.js not found -- install: sudo apt install nodejs npm"
fi
if ! command -v python3 &>/dev/null; then
  echo "  [!!] Python3 not found -- install: sudo apt install python3 python3-pip"
fi
if ! command -v curl &>/dev/null; then
  sudo apt-get install -y curl 2>/dev/null || true
fi

# Install nebula globally
cp "$NEBULA_DIR/nebula" /usr/local/bin/nebula
chmod +x /usr/local/bin/nebula

# Set NEBULA_DIR permanently
if ! grep -q "NEBULA_DIR" ~/.bashrc 2>/dev/null; then
  echo "export NEBULA_DIR=\"$NEBULA_DIR\"" >> ~/.bashrc
fi
export NEBULA_DIR="$NEBULA_DIR"

# Create config dir
mkdir -p "$HOME/.nebula"

echo "  [OK] Nebula v3 installed!"
echo ""
echo "  Set your API key:"
echo "    nebula key openrouter <your-key>"
echo ""
echo "  Then try:"
echo "    nebula version"
echo '    nebula "hello"'
echo '    nebula project "a todo app with Flask"'
echo ""
