#!/usr/bin/env bash
# Build script for Cloudflare Pages.
#
# Cloudflare Pages settings:
#   Build command:          bash site/build.sh
#   Build output directory: site/site
#   Environment variable:   SKIP_DEPENDENCY_INSTALL=1
set -euo pipefail

BAGATTO_URL="${BAGATTO_URL:-https://bagatto.co/builds/bag-x86_64-static.v0-6-5.tar.gz}"
NVIM_VERSION="${NVIM_VERSION:-v0.12.6}"

TOOLS="$(mktemp -d)"
trap 'rm -rf "$TOOLS"' EXIT

# 1. Static Bagatto binary (`bag`)
curl -fsSL --retry 3 "$BAGATTO_URL" | tar -xz -C "$TOOLS"
BAG_BIN="$(find "$TOOLS" -maxdepth 2 -type f \( -name bag -o -name bagatto \) | head -n 1)"
if [[ -z "$BAG_BIN" ]]; then
  echo "error: could not find bag binary in $BAGATTO_URL" >&2
  exit 1
fi
chmod +x "$BAG_BIN"

# 2. Neovim for build-time syntax highlighting (site/highlight.janet)
curl -fsSL --retry 3 "https://github.com/neovim/neovim/releases/download/${NVIM_VERSION}/nvim-linux-x86_64.tar.gz" \
  | tar -xz -C "$TOOLS"
export PATH="$TOOLS/nvim-linux-x86_64/bin:$PATH"

# 3. Render site/ -> site/site/
cd site
"$BAG_BIN" index.janet
test -f site/index.html
grep -q 'class="Comment"' site/index.html
