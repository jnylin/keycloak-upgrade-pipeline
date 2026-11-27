#!/usr/bin/env bash
# Deploys providers and themes from a TESTED build to the server. Run manually only.
#
#   ./deploy.sh --dry-run     show what would change
#   ./deploy.sh               check, show diff, ask, deploy, kc.sh build
#   ./deploy.sh -c file.conf  other config, default deploy.conf
#
# Refuses if ./test.sh has not passed this exact release.env and this exact
# build, if release.env is not committed, if the test is older than
# TEST_MAX_AGE_DAYS or if a ref does not exist on GIT_BASE (not pushed).
#
# Does NOT restart Keycloak, so no migration happens. cutover.sh does that,
# after a database backup (instructions are printed at the end).
set -euo pipefail
trap 'echo; echo "Interrupted." >&2; exit 130' INT
source "$(dirname "$0")/lib.sh"

MODE=deploy
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) MODE=dry ;;
        -c) CONF="$2"; shift ;;
        -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
    shift
done
load_config
: "${KC_HOME_PROD:?set KC_HOME_PROD in deploy.conf}"
target="${SSH_HOST:-local}:$KC_HOME_PROD"

# ---- Gates --------------------------------------------------------------------
[[ -f "$CFG/.tested" ]] || die "No passing local test. Run ./test.sh first."
# shellcheck source=/dev/null
PIPELINE_SHA256=""
source "$CFG/.tested"
[[ "$RELEASE_ENV_SHA256" == "$(sha256sum "$CFG/release.env" | cut -d' ' -f1)" ]] \
    || die "release.env has changed since the test. Run ./test.sh again."
[[ -f "$DIST/SHA256SUMS" && "$DIST_SUMS_SHA256" == "$(sha256sum "$DIST/SHA256SUMS" | cut -d' ' -f1)" ]] \
    || die "The build in dist/ is not the one that was tested. Run ./test.sh again."
[[ "$PIPELINE_SHA256" == "$(pipeline_sha256)" ]] \
    || die "The pipeline scripts have changed since the test (tested with ${PIPELINE_VERSION:-unknown}, now $(pipeline_version)). Run ./test.sh again."
(cd "$DIST" && sha256sum --quiet -c SHA256SUMS) || die "The files in $DIST do not match SHA256SUMS."
age_days=$(( ($(date +%s) - TESTED_AT) / 86400 ))
[[ $age_days -le $TEST_MAX_AGE_DAYS ]] \
    || die "The test is $age_days days old (max $TEST_MAX_AGE_DAYS). Take a fresh dump and run ./test.sh."
if [[ -n "$(git -C "$CFG" status --porcelain -- release.env 2>/dev/null)" ]] \
    || ! git -C "$CFG" cat-file -e HEAD:release.env 2>/dev/null; then
    die "release.env is not committed. Commit it first (\"Release: Keycloak $KEYCLOAK_VERSION + ...\")."
fi
# Everything that was built must exist on GIT_BASE (in a branch or tag), not only in a local clone.
while read -r kind repo ref sha rest; do
    [[ $kind == PROVIDER || $kind == THEME ]] || continue
    gd=$(LOCAL_REPOS="" repo_dir "$repo") || die "Cannot reach $GIT_BASE/$repo.git"
    [[ -n "$(git -C "$gd" for-each-ref --contains "$sha" 2>/dev/null)" ]] \
        || die "$repo: commit ${sha:0:8} ($ref) is not in any branch/tag on $GIT_BASE. Push it first."
done <"$DIST/BUILDINFO"
echo "Passing test from $(date -d "@$TESTED_AT" '+%F %R') ($age_days days ago), dump $DUMP"

# ---- Check the target -------------------------------------------------------------
remote_version=$(remote <<<"grep -oP 'Version \K\S+' '$KC_HOME_PROD/version.txt'" 2>/dev/null || true)
[[ "$remote_version" == "$KEYCLOAK_VERSION" ]] \
    || die "$target is Keycloak '${remote_version:-?}', the release is $KEYCLOAK_VERSION."
# Never into the running installation: kc.sh build rewrites lib/ under a running server.
KC_LINK="${KC_LINK:-/opt/keycloak}"
live=$(remote <<<"readlink -f '$KC_LINK' 2>/dev/null; echo; readlink -f '$KC_HOME_PROD'" 2>/dev/null | xargs || true)
read -r live_dir home_dir <<<"$live"
[[ -z "$live_dir" || "$live_dir" != "$home_dir" ]] \
    || die "$KC_HOME_PROD is the installation that is running now ($KC_LINK points to it). Copy it to a new directory (e.g. sudo cp -a $home_dir $home_dir-2), point KC_HOME_PROD there and switch with cutover.sh."

# ---- Diff ---------------------------------------------------------------------
echo
echo "Changes on $target:"
for d in providers themes; do
    echo "== $d"
    out=$(rsync -rlc --delete -n --itemize-changes --exclude=README.md \
        "$DIST/$d/" "$(dest "$KC_HOME_PROD/$d/")") || die "rsync of $d failed"
    out=$(grep -v '^\.d' <<<"$out" || true)
    if [[ -n "$out" ]]; then echo "$out"; else echo "  (no changes)"; fi
done
[[ $MODE == dry ]] && { echo; echo "Dry run, nothing changed."; exit 0; }
echo
confirm "Deploy to $target and run kc.sh build?" || exit 1

# ---- Deploy: a copy of the current state is kept in .deploy-prev/ -----------------------
S="${REMOTE_SUDO:-}"
remote <<<"set -e; cd '$KC_HOME_PROD'
$S rm -rf .deploy-prev .deploy-new
$S mkdir -p .deploy-prev .deploy-new
$S cp -a providers themes .deploy-prev/
$S cp -a providers themes .deploy-new/"
for d in providers themes; do
    rsync -rlc --delete --exclude=README.md ${S:+--rsync-path="$S rsync"} \
        "$DIST/$d/" "$(dest "$KC_HOME_PROD/.deploy-new/$d/")"
done
remote <<<"set -e; cd '$KC_HOME_PROD'
for d in providers themes; do $S rm -rf \"\$d\"; $S mv \".deploy-new/\$d\" \"\$d\"; done
$S rmdir .deploy-new
(cd providers && $S sha256sum *.jar)
$S bin/kc.sh build"

echo
echo "Deployed to $target. The previous providers/ and themes/ are in $KC_HOME_PROD/.deploy-prev/."
echo "Remaining: the cutover, on the server in tmux/screen (stop, backup, symlink, start, rollback on failure):"
echo "  sudo ./cutover.sh --dry-run $KC_HOME_PROD"
echo "  sudo ./cutover.sh $KC_HOME_PROD"
