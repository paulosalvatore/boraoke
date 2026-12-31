#!/usr/bin/env bash
# The merge gate, run locally (GitHub Actions no longer runs it).
# Usage: scripts/verify-green.sh [commit]   (default: HEAD)
#
# Runs against a throwaway clone of the COMMIT, in a scrubbed environment, so
# that .env files, exported secrets and uncommitted changes cannot leak into it.
# The same steps the former .github/workflows/ci.yml ran.
set -euo pipefail

NODE_WANT=24
if [ -z "${VG_CLEAN:-}" ]; then
  exec env -i VG_CLEAN=1 CI=true HOME="$HOME" PATH="$PATH" USER="${USER:-}" \
    LANG="${LANG:-en_US.UTF-8}" TMPDIR="${TMPDIR:-/tmp}" \
    AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true \
    bash "$0" "$@"
fi

cd "$(dirname "$0")/.."
sha=$(git rev-parse --verify "${1:-HEAD}^{commit}")
git_dir=$(cd "$(git rev-parse --git-common-dir)" && pwd)
[ -z "$(git status --porcelain)" ] || echo "verify-green: note - uncommitted changes are NOT part of this run"

# Match the Node major CI used when it is installed; warn otherwise.
node_major() { node -p 'process.versions.node.split(".")[0]'; }
if [ "$(node_major)" != "$NODE_WANT" ]; then
  for d in "$HOME"/.nvm/versions/node/v"$NODE_WANT".*/bin /opt/homebrew/opt/node@"$NODE_WANT"/bin /usr/local/opt/node@"$NODE_WANT"/bin; do
    if [ -x "$d/node" ]; then PATH="$d:$PATH"; break; fi
  done
  [ "$(node_major)" = "$NODE_WANT" ] || echo "verify-green: WARNING - Node $NODE_WANT not installed, using $(node -v)"
fi

tmp=$(mktemp -d "${TMPDIR%/}/vg.XXXXXX")
pids=()
cleanup() {
  status=$?
  for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done
  if declare -F cleanup_extra >/dev/null; then cleanup_extra || true; fi
  rm -rf "$tmp"
  if [ "$status" -eq 0 ]; then echo "verify-green: GREEN ($sha)"; else echo "verify-green: RED (exit $status, $sha)"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

step() { echo; echo "=== verify-green: $*"; }

git clone -q --shared --no-checkout "$git_dir" "$tmp/src"
git -C "$tmp/src" checkout -q --detach "$sha"
cd "$tmp/src"
echo "verify-green: commit $sha, node $(node -v)"

free_port() { node -e 's=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})'; }
tv_port=$(free_port)
step "npm ci";                          npm ci
step "rotation engine unit tests";      (cd packages/rotation-engine && node --test)
step "build";                           npm run build
step "old-Chromium runtime gate"
NODE_OPTIONS="--localstorage-file=$tmp/tv-ls.json" ./node_modules/.bin/next start -p "$tv_port" &
pids+=($!)
for _ in $(seq 1 30); do
  curl -sS --max-time 2 -o /dev/null "http://localhost:$tv_port/default/tv" && break
  sleep 1
done
TV_RUNTIME_CDP_PORT=$(free_port) node scripts/tv-runtime-check.mjs --url "http://localhost:$tv_port/default/tv"
step "unit tests";                      npm test
step "playwright chromium";             npx --no-install playwright install chromium
# playwright.config.ts and e2e/paste-link.spec.ts also use PORT+1000 (YouTube stub):
# pick a pair where both are free and in range.
export PORT=$(node -e '
const net = require("net");
const listen = (p) => new Promise((ok) => { const s = net.createServer(); s.once("error", () => ok(null)); s.listen(p, "127.0.0.1", () => ok(s)); });
(async () => {
  for (let i = 0; i < 100; i++) {
    const a = await listen(0); const port = a.address().port;
    const b = port <= 64535 ? await listen(port + 1000) : null;
    a.close(); if (b) { b.close(); console.log(port); return; }
  }
  process.exit(1);
})();')
[ -n "$PORT" ] || { echo "verify-green: no free port pair"; exit 1; }
step "playwright e2e";                  NODE_OPTIONS="--localstorage-file=$tmp/e2e-ls.json" npm run test:e2e
