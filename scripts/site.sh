#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Script: site.sh
# Purpose: Install or update a static site on the server (run from your Mac):
#          copies the file next to sites/ under a name the import ignores, has
#          the Caddy of the proxy check it together with the other site files,
#          moves it into place and reloads the proxy (graceful, no downtime).
#          caddy-docker-proxy imports sites/*.caddy as one block, so one file
#          that cannot load (a syntax error, a host or snippet name that
#          another file has too, a missing certificate file) would drop every
#          static site at its next poll. Checked first, it never gets there.
#          A refused reload puts the previous file back: the check cannot see
#          the label sites, and a host that labels serve too would take that
#          site over at the next poll. Only --from-labels keeps the file then,
#          for a project moving its own label site to a static one.
# Usage:
#   ./scripts/site.sh [--from-labels] FILE [USER@HOST]
#   (USER@HOST defaults to VPS_TARGET in .env)
# ==============================================================================

PROJECT_ROOT="$( cd "$( dirname "${BASH_SOURCE[0]}" )/.." && pwd )"
FROM_LABELS=false
if [ "${1:-}" = --from-labels ]; then
  FROM_LABELS=true
  shift
fi
FILE="${1:?Usage: ./scripts/site.sh [--from-labels] FILE [USER@HOST]}"
REMOTE_TARGET="${2:-$(sed -n 's/^VPS_TARGET=//p' "$PROJECT_ROOT/.env" 2>/dev/null || true)}"
NAME="$(basename "$FILE")"

if [ -z "$REMOTE_TARGET" ]; then
  echo "❌ Error: Missing remote VPS SSH target (argument or VPS_TARGET in .env)."
  exit 1
fi
case "$NAME" in
  *[!A-Za-z0-9._-]* | .*) echo "❌ Use a plain file name: letters, digits, '.', '_' and '-'"; exit 1 ;;
  *.caddy) ;;
  *) echo "❌ The file name must end in .caddy (the import takes sites/*.caddy)"; exit 1 ;;
esac

echo "📦 Copying $NAME to $REMOTE_TARGET..."
scp "$FILE" "$REMOTE_TARGET:caddy-front/sites/.$NAME.new"

echo "🔍 Checking it with the other site files, then installing it..."
# shellcheck disable=SC2087 # $NAME expands here on purpose
ssh "$REMOTE_TARGET" bash -s <<EOF
set -euo pipefail
cd caddy-front/sites
# The check config: the global options of the live config (the global block that
# caddy-docker-proxy writes first, from the labels of the proxy), then every site file
# with the new one in place, as the live config will hold them
docker exec caddy-front-caddy-1 sh -c 'mkdir -p /tmp/site-check && rm -f /tmp/site-check/* \
  && { cp /etc/caddy/sites/*.caddy /tmp/site-check/ 2>/dev/null || true; } \
  && cp /etc/caddy/sites/.$NAME.new /tmp/site-check/$NAME \
  && awk "NR == 1 && \\\$0 != \"{\" { exit } { print } \\\$0 == \"}\" { exit }" \
       /config/caddy/Caddyfile.autosave > /tmp/site-check/Caddyfile \
  && echo "import /tmp/site-check/*.caddy" >> /tmp/site-check/Caddyfile'
if ! docker exec caddy-front-caddy-1 caddy validate --config /tmp/site-check/Caddyfile --adapter caddyfile; then
  rm -f .$NAME.new
  echo "❌ $NAME does not load with the other site files: nothing changed"
  exit 1
fi
rm -f .$NAME.old
if [ -f $NAME ]; then cp $NAME .$NAME.old; fi
mv .$NAME.new $NAME
if ! docker exec caddy-front-caddy-1 caddy reload --force --config /config/caddy/Caddyfile.autosave --adapter caddyfile; then
  if [ $FROM_LABELS = true ]; then
    echo "⏳ The reload was refused (its error is above), as expected while your containers still"
    echo "   carry labels for the same hosts: the file is in place, and caddy-docker-proxy switches"
    echo "   to it at its next poll (30 s)."
    exit 0
  fi
  if [ -f .$NAME.old ]; then mv .$NAME.old $NAME; else rm -f $NAME; fi
  docker exec caddy-front-caddy-1 caddy reload --force --config /config/caddy/Caddyfile.autosave --adapter caddyfile || true
  echo "❌ The reload was refused (its error is above): the previous file is back. A host that"
  echo "   labels serve too is refused; for your own label site, run again with --from-labels."
  echo "   A label site of that host can take one more poll of the proxy (30 s) to come back."
  exit 1
fi
rm -f .$NAME.old
EOF
echo "✨ $NAME installed on $REMOTE_TARGET! 🎉"
