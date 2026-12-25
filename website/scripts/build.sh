#!/bin/sh
set -eu

# Production runs OpenNext migrate before building. It requires a clean root.
# PR builds run this script directly, then Wrangler looks in the site root.
if [ -n "${WORKERS_CI_BRANCH:-}" ] && [ "$WORKERS_CI_BRANCH" != main ]; then
  cp cloudflare/wrangler.jsonc wrangler.jsonc
  exec opennextjs-cloudflare build --openNextConfigPath cloudflare/open-next.config.ts
fi

exec next build
