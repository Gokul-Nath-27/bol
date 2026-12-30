#!/bin/zsh
# Deploys the Gokul-Nath-27/bol fork site (public/ as an assets-only Worker named "bol" on bol.gokullabs.com, workers.dev kept on).
# Usage: fork-site/deploy.sh ["message"]
# Stamps styles.css and main.js links with a content hash so long-cached files never go stale.
set -euo pipefail
cd "$(dirname "$0")/public"
for FILE in styles.css main.js; do
  HASH="$(shasum -a 256 "$FILE" | cut -c1-10)"
  for PAGE in *.html; do
    sed -i '' -E "s#(href|src)=\"(/?)${FILE//./\\.}(\\?v=[0-9a-f]+)?\"#\\1=\"\\2${FILE}?v=${HASH}\"#g" "$PAGE"
  done
done
cd ..
npx -y wrangler@4 deploy --message "${1:-Deploy}"
