#!/usr/bin/env bash
# Builds the release in release.env into dist/<version>-<hash>/:
#   providers/*.jar, themes/<name>/ (one per line in THEMES), SHA256SUMS, BUILDINFO
# That directory is what test.sh tests and deploy.sh deploys.
#
#   ./build.sh               build (with tests)
#   ./build.sh -c file.conf  other config, default deploy.conf
set -euo pipefail
trap 'echo; echo "Interrupted." >&2; exit 130' INT
source "$(dirname "$0")/lib.sh"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -c) CONF="$2"; shift ;;
        -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
    shift
done
load_config

[[ -z "$(provider_lines)" ]] || command -v mvn >/dev/null || die "mvn not found"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
OUT="$TMP/out"
mkdir -p "$OUT/providers" "$OUT/themes"
ERRORS=0
{
    echo "KEYCLOAK_VERSION=$KEYCLOAK_VERSION"
    echo "RELEASE_ENV_SHA256=$(sha256sum "$CFG/release.env" | cut -d' ' -f1)"
    echo "BUILT=$(date -Iseconds)"
} >"$OUT/BUILDINFO"

# Warns if a local clone has changes that will not be part of the build.
warn_dirty() {
    local dir="$1" name="$2"
    if [[ -d "$dir/.git" && -n "$(git -C "$dir" status --porcelain --untracked-files=no)" ]]; then
        warn "$name has uncommitted changes in $dir. They will NOT be part of the build."
    fi
}

echo "Building release $KEYCLOAK_VERSION ($RELEASE_HASH):"
while IFS='|' read -r repo ref jar ids; do
    gd=$(repo_dir "$repo")
    warn_dirty "$gd" "$repo"
    sha=$(git -C "$gd" rev-parse --verify --quiet "$ref^{commit}") \
        || { echo "  ERROR: cannot find $ref in $repo" >&2; ERRORS=1; continue; }
    printf '  %-40s %s (%s)\n' "$repo" "$ref" "${sha:0:8}"
    echo "PROVIDER $repo $ref $sha $jar" >>"$OUT/BUILDINFO"

    # Is the provider built against the Keycloak version that will run it?
    kcv=$(git -C "$gd" show "$sha:pom.xml" | grep -oP '<keycloak.version>\K[^<]+' | head -1 || true)
    if [[ "$kcv" != "$KEYCLOAK_VERSION" ]]; then
        echo "    ERROR: pom.xml has keycloak.version=${kcv:-?}, the release is $KEYCLOAK_VERSION." >&2
        echo "           Bump it in $repo, build, test, commit and update the ref in release.env." >&2
        ERRORS=1
        continue
    fi

    src="$TMP/src/$repo"
    mkdir -p "$src"
    git -C "$gd" archive --format=tar "$sha" | tar -x -C "$src"
    log="$TMP/$repo.mvn.log"
    if ! mvn -B -q -f "$src/pom.xml" package >"$log" 2>&1; then
        echo "    ERROR: mvn package failed. Last lines:" >&2
        tail -30 "$log" | sed 's/^/      /' >&2
        ERRORS=1
        continue
    fi
    if [[ ! -f "$src/target/$jar" ]]; then
        echo "    ERROR: $jar was not created. target/ contains: $(cd "$src/target" && ls ./*.jar 2>/dev/null | xargs)" >&2
        ERRORS=1
        continue
    fi
    cp "$src/target/$jar" "$OUT/providers/"
done < <(provider_lines)

# External jars: fetched from a fixed URL and must have exactly the sha256 given in release.env.
while IFS='|' read -r url want jar ids; do
    [[ "$want" =~ ^[0-9a-f]{64}$ ]] \
        || { echo "  ERROR: $jar: '$want' is not a sha256 (compute it with sha256sum on a reviewed download)" >&2; ERRORS=1; continue; }
    cached="$CACHE_DIR/external/$want.jar"
    if [[ ! -f "$cached" ]]; then
        mkdir -p "$CACHE_DIR/external"
        curl -sSfL --proto '=https' -o "$TMP/dl.jar" "$url" \
            || { echo "  ERROR: could not fetch $url" >&2; ERRORS=1; continue; }
        got=$(sha256sum "$TMP/dl.jar" | cut -d' ' -f1)
        if [[ "$got" != "$want" ]]; then
            echo "  ERROR: $jar has sha256 $got, release.env says $want. The file changed upstream or the URL is wrong." >&2
            ERRORS=1; continue
        fi
        mv "$TMP/dl.jar" "$cached"
    fi
    printf '  %-40s %s\n' "$jar" "(external, sha256 ${want:0:12})"
    echo "EXTERNAL $url $want $jar" >>"$OUT/BUILDINFO"
    cp "$cached" "$OUT/providers/$jar"
done < <(external_lines)

while IFS='|' read -r trepo tref tname; do
    [[ -n "$trepo" && -n "$tref" && -n "$tname" ]] \
        || { echo "  ERROR: THEMES line '$trepo|$tref|$tname' must be repo|ref|name" >&2; ERRORS=1; continue; }
    [[ ! -e "$OUT/themes/$tname" ]] \
        || { echo "  ERROR: theme $tname appears more than once in THEMES" >&2; ERRORS=1; continue; }
    gd=$(repo_dir "$trepo")
    warn_dirty "$gd" "$trepo"
    if sha=$(git -C "$gd" rev-parse --verify --quiet "$tref^{commit}"); then
        printf '  %-40s %s (%s) -> themes/%s\n' "$trepo" "$tref" "${sha:0:8}" "$tname"
        echo "THEME $trepo $tref $sha $tname" >>"$OUT/BUILDINFO"
        mkdir -p "$OUT/themes/$tname"
        git -C "$gd" archive --format=tar "$sha" \
            | tar -x -C "$OUT/themes/$tname" --exclude='.git*' --exclude='README*' --exclude='*~'
        ls "$OUT/themes/$tname"/*/theme.properties >/dev/null 2>&1 \
            || { echo "  ERROR: theme $tname has no */theme.properties" >&2; ERRORS=1; }
    else
        echo "  ERROR: cannot find $tref in $trepo" >&2; ERRORS=1
    fi
done < <(theme_lines)

[[ $ERRORS -eq 0 ]] || die "Build failed, nothing written to dist/."

(cd "$OUT" && find providers themes -type f | LC_ALL=C sort | xargs -r -d '\n' sha256sum >SHA256SUMS)
rm -rf "$DIST"
mkdir -p "$(dirname "$DIST")"
mv "$OUT" "$DIST"
echo "Done: $DIST"
