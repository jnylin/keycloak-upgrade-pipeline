# Shared by build.sh, check.sh, test.sh and deploy.sh. Sourced, not executed.
# shellcheck shell=bash

# ROOT: where the scripts are. CFG: where your release.env, deploy.conf, conf/ and
# state (.tested, dist/, work/) are. CFG is KC_PIPELINE_DIR if set, else the current
# directory if it has a release.env, else ROOT. Exported so that test.sh -> build.sh
# and check.sh use the same directory.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -n "${KC_PIPELINE_DIR:-}" ]]; then
    CFG="$(cd "$KC_PIPELINE_DIR" && pwd)" || { echo "ERROR: KC_PIPELINE_DIR=$KC_PIPELINE_DIR does not exist" >&2; exit 1; }
elif [[ -f "$PWD/release.env" ]]; then
    CFG="$PWD"
else
    CFG="$ROOT"
fi
export KC_PIPELINE_DIR="$CFG"

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

# Reads deploy.conf (or CONF) and release.env. Sets defaults.
load_config() {
    local conf="${CONF:-$CFG/deploy.conf}"
    if [[ -f "$conf" ]]; then
        # shellcheck source=/dev/null
        source "$conf"
    elif [[ -n "${CONF:-}" ]]; then
        die "Missing $conf"
    fi
    [[ -f "$CFG/release.env" ]] || die "Missing $CFG/release.env. Start with: cp $ROOT/release.env.example $CFG/release.env"
    # shellcheck source=/dev/null
    source "$CFG/release.env"

    : "${KEYCLOAK_VERSION:?set KEYCLOAK_VERSION in release.env}"
    GIT_BASE="${GIT_BASE:-}"
    LOCAL_REPOS="${LOCAL_REPOS:-}"
    CACHE_DIR="${CACHE_DIR:-$HOME/.cache/keycloak-upgrade-pipeline}"
    WORK_DIR="${WORK_DIR:-$CFG/work}"
    KC_DIST="${KC_DIST:-/opt/keycloak-$KEYCLOAK_VERSION}"
    PG_IMAGE="${PG_IMAGE:-postgres:16-alpine}"
    DB_SCHEMA="${DB_SCHEMA:-public}"
    TEST_HTTP_PORT="${TEST_HTTP_PORT:-18080}"
    TEST_MGMT_PORT="${TEST_MGMT_PORT:-19000}"
    TEST_PG_PORT="${TEST_PG_PORT:-15432}"
    TEST_MAX_AGE_DAYS="${TEST_MAX_AGE_DAYS:-14}"

    RELEASE_HASH=$(sha256sum "$CFG/release.env" | cut -c1-10)
    DIST="$CFG/dist/$KEYCLOAK_VERSION-$RELEASE_HASH"
}

# Fingerprint of the scripts that test and deploy. test.sh writes it to .tested and
# deploy.sh refuses if it differs, so a release is deployed by the code that tested it.
PIPELINE_FILES=(lib.sh build.sh check.sh test.sh deploy.sh)
pipeline_sha256() { (cd "$ROOT" && cat "${PIPELINE_FILES[@]}") | sha256sum | cut -d' ' -f1; }
# Human-readable version of the scripts, for the stamp and the report.
pipeline_version() {
    git -C "$ROOT" describe --tags --always --dirty 2>/dev/null || echo "no git, sha256 $(pipeline_sha256 | cut -c1-12)"
}

# Lines in PROVIDERS, THEMES and EXTERNAL_PROVIDERS without blank lines and comments.
provider_lines() { grep -vE '^\s*(#|$)' <<<"${PROVIDERS:-}" || true; }
theme_lines() { grep -vE '^\s*(#|$)' <<<"${THEMES:-}" || true; }
external_lines() { grep -vE '^\s*(#|$)' <<<"${EXTERNAL_PROVIDERS:-}" || true; }
# All jars, own and external. Fields 3 and 4 (jar, ids) mean the same in both.
jar_lines() { provider_lines; external_lines; }

# All expected "spi:id" from PROVIDERS and EXTERNAL_PROVIDERS, one per line.
expected_ids() {
    local a b jar ids
    while IFS='|' read -r a b jar ids; do
        tr ',' '\n' <<<"$ids"
    done < <(jar_lines)
}

# Prints a git directory where refs for the repo can be resolved.
# LOCAL_REPOS set and the clone exists: use it (only committed content is built).
# Otherwise: bare clone in CACHE_DIR, updated from GIT_BASE.
repo_dir() {
    local name="$1" dir
    if [[ -n "$LOCAL_REPOS" && -d "$LOCAL_REPOS/$name/.git" ]]; then
        echo "$LOCAL_REPOS/$name"
        return
    fi
    [[ -n "$GIT_BASE" ]] || die "GIT_BASE is not set in deploy.conf (needed to fetch $name)"
    mkdir -p "$CACHE_DIR"
    dir="$CACHE_DIR/$name.git"
    if [[ -d "$dir" ]]; then
        git -C "$dir" fetch --quiet --prune --tags origin '+refs/heads/*:refs/heads/*' >&2
    else
        git clone --quiet --bare "$GIT_BASE/$name.git" "$dir" >&2
    fi
    echo "$dir"
}

# Runs a script (stdin) on the deploy target: over SSH, or locally if SSH_HOST is empty.
remote() {
    if [[ -n "${SSH_HOST:-}" ]]; then ssh "$SSH_HOST" bash -s; else bash -s; fi
}
dest() { if [[ -n "${SSH_HOST:-}" ]]; then echo "$SSH_HOST:$1"; else echo "$1"; fi; }

confirm() {
    [[ "${ASSUME_YES:-0}" -eq 1 ]] && return 0
    local a
    read -r -p "$1 [y/N] " a
    [[ "$a" == [yY] ]]
}
