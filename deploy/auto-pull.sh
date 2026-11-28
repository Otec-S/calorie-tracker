#!/bin/bash
# calorie-tracker auto-deploy. Run by calorie-deploy.service (User=caldeploy) on a timer.
#
# Installed root-owned as /usr/local/bin/calorie-pull and NEVER run from the
# repo: otherwise any push to master could replace the deploy script itself.
# After changing this file in the repo — review the diff and reinstall by hand.
#
# Deploys origin/master only if:
#   - every new commit is signed by a key in /etc/calorie-tracker/allowed_signers;
#   - history is linear (new master descends from current HEAD, no force-push);
#   - the frontend and backend both build. Otherwise rolls back and rebuilds
#     the previous version.
set -euo pipefail

# Env overrides are only for testing the script locally
REPO_DIR="${CT_REPO_DIR:-/var/www/calorie-tracker}"
ALLOWED_SIGNERS="${CT_ALLOWED_SIGNERS:-/etc/calorie-tracker/allowed_signers}"
RUN_DIR="${RUNTIME_DIRECTORY:-/run/calorie-deploy}"
STATE_DIR="${STATE_DIRECTORY:-/var/lib/calorie-deploy}"
FAILED_FILE="$STATE_DIR/last-failed-commit"

# husky's "prepare" script would rewrite core.hooksPath on the server — not needed here
export HUSKY=0
export npm_config_cache="${CACHE_DIRECTORY:-/var/cache/calorie-deploy}"
export npm_config_update_notifier=false npm_config_fund=false npm_config_audit=false

cd "$REPO_DIR"

BEFORE=$(git rev-parse HEAD)
git fetch origin master --quiet
AFTER=$(git rev-parse origin/master)

if [ "$BEFORE" = "$AFTER" ]; then
    exit 0
fi
# This commit already failed checks — stay quiet until the next push
if [ -f "$FAILED_FILE" ] && [ "$(cat "$FAILED_FILE")" = "$AFTER" ]; then
    exit 0
fi

fail() {
    echo "ERROR: $*" >&2
    echo "$AFTER" > "$FAILED_FILE"
    exit 1
}

build() {
    npm ci --no-audit --no-fund \
        && npm run build \
        && npm --prefix server ci --no-audit --no-fund \
        && npm --prefix server run build
}

echo "New commits detected: $BEFORE -> $AFTER"

# 1. Fast-forward only: protects against rolling back to an older (even signed) version
if ! git merge-base --is-ancestor "$BEFORE" "$AFTER"; then
    fail "origin/master is not a descendant of HEAD (force-push?), deploy manually"
fi

# 2. Signature of every new commit
[ -r "$ALLOWED_SIGNERS" ] || fail "$ALLOWED_SIGNERS is missing"
for commit in $(git rev-list "$BEFORE..$AFTER"); do
    if ! git -c gpg.ssh.allowedSignersFile="$ALLOWED_SIGNERS" verify-commit "$commit"; then
        fail "commit $commit is not signed by a trusted key, refusing to deploy"
    fi
done

# 3. Switch code and build; on failure roll back and rebuild the previous version,
#    so dist/ and server/dist/ never stay half-built
git reset --hard --quiet "$AFTER"
if ! build; then
    echo "Build of $AFTER failed, rolling back to $BEFORE" >&2
    git reset --hard --quiet "$BEFORE"
    if ! build; then
        echo "WARNING: rebuild of $BEFORE failed too, dist/ may be inconsistent" >&2
    fi
    fail "build failed for $AFTER"
fi

rm -f "$FAILED_FILE"
# The unit's ExecStartPost (as root) restarts calorie-api
touch "$RUN_DIR/restart-needed"
echo "Deployed $AFTER, restart requested"
