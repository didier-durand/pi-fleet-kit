#!/usr/bin/env bash
# /usr/local/bin/docker — the fleet's PATH shim (installed by Dockerfile.pi).
#
# /usr/local/bin precedes /usr/bin in PATH, so an agent typing `docker …` lands
# here. With the fleet mounted, this delegates to the guard in fleet/ (mounted
# read-only at /fleet), which enforces the wiring rules and prefixes names.
# Without /fleet (a bare image: CI smoke, a one-off container) there is no
# fleet context to enforce, so it runs the real CLI and says so once on stderr
# — a broken shim must never look like a broken Docker.
set -euo pipefail

REAL_DOCKER="${PI_REAL_DOCKER:-/usr/bin/docker}"
GUARD="/fleet/docker-guard.sh"

if [[ -x "$GUARD" ]]; then
	exec "$GUARD" "$@"
fi

echo "docker: /fleet not mounted — running the unguarded CLI (no fleet context)" >&2
exec "$REAL_DOCKER" "$@"
