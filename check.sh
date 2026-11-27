#!/usr/bin/env bash
# Checks that a Keycloak installation has the providers and themes listed in release.env.
#
#   ./check.sh [--kc-home DIR]                 static: files, sha256, META-INF/services, themes
#              [--url URL --client-id ID]      runtime: /admin/serverinfo (secret in $KC_CHECK_SECRET)
#              [--log FILE]                    look for errors in Keycloak's startup log
#              [--compare OLD_KC_HOME]         did anything go missing compared to the previous installation?
#              [--no-dist]                     do not compare sha256 with dist/ (e.g. a hand-installed KC)
#              [-c file.conf]
#
# Default --kc-home is KC_DIST. Exits with 1 if anything is wrong.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

KC_HOME="" URL="" CLIENT_ID="" LOG="" COMPARE="" USE_DIST=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --kc-home)   KC_HOME="$2"; shift ;;
        --url)       URL="${2%/}"; shift ;;
        --client-id) CLIENT_ID="$2"; shift ;;
        --log)       LOG="$2"; shift ;;
        --compare)   COMPARE="${2%/}"; shift ;;
        --no-dist)   USE_DIST=0 ;;
        -c)          CONF="$2"; shift ;;
        -h|--help)   sed -n '2,11p' "$0"; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
    shift
done
load_config
KC_HOME="${KC_HOME:-$KC_DIST}"
KC_HOME="${KC_HOME%/}"
[[ -x "$KC_HOME/bin/kc.sh" ]] || die "$KC_HOME is not a Keycloak directory"

FAILS=0
ok()   { printf '  ok    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
note() { printf '  --    %s\n' "$*"; }

echo "Checking $KC_HOME against release $KEYCLOAK_VERSION ($RELEASE_HASH)"

# ---- Version ------------------------------------------------------------------
v=$(grep -oP 'Version \K\S+' "$KC_HOME/version.txt" 2>/dev/null || echo "?")
[[ "$v" == "$KEYCLOAK_VERSION" ]] && ok "Keycloak $v" || fail "Keycloak is $v, release.env says $KEYCLOAK_VERSION"

# ---- Providers (static) -------------------------------------------------------
echo "Providers:"
declare -A EXPECTED_JARS=()
while IFS='|' read -r repo ref jar ids; do
    EXPECTED_JARS[$jar]=1
    f="$KC_HOME/providers/$jar"
    if [[ ! -f "$f" ]]; then
        fail "$jar is missing from providers/"
        continue
    fi
    # Every class registered in META-INF/services must exist in the jar.
    listing=$(unzip -Z1 "$f" 2>/dev/null) || { fail "$jar cannot be read as a zip"; continue; }
    services=$(grep -E '^META-INF/services/.+[^/]$' <<<"$listing" || true)
    if [[ -z "$services" ]]; then
        fail "$jar has no META-INF/services, Keycloak will find no providers in it"
        continue
    fi
    missing=""
    n=0
    for s in $services; do
        while read -r cls; do
            n=$((n + 1))
            grep -qxF "${cls//.//}.class" <<<"$listing" || missing+=" $cls"
        done < <(unzip -p "$f" "$s" | sed 's/#.*//; s/\s//g' | grep -v '^$')
    done
    if [[ -n "$missing" ]]; then
        fail "$jar registers classes that are missing:$missing"
    else
        ok "$jar ($n registrations in META-INF/services)"
    fi
done < <(jar_lines)

for f in "$KC_HOME"/providers/*.jar; do
    [[ -e "$f" ]] || continue
    j=$(basename "$f")
    [[ -n "${EXPECTED_JARS[$j]:-}" ]] || fail "$j is in providers/ but not in release.env"
done

# ---- Themes -------------------------------------------------------------------
echo "Themes:"
while IFS='|' read -r _ _ tname; do
    tp=$(ls "$KC_HOME/themes/$tname"/*/theme.properties 2>/dev/null || true)
    if [[ -n "$tp" ]]; then
        ok "themes/$tname ($(for p in $tp; do basename "$(dirname "$p")"; done | xargs))"
    else
        fail "themes/$tname/*/theme.properties is missing"
    fi
done < <(theme_lines)
# Theme directories that are not in release.env (cf. providers/ above).
for d in "$KC_HOME"/themes/*/; do
    [[ -e "$d" ]] || continue
    t=$(basename "$d")
    theme_lines | cut -d'|' -f3 | grep -qxF "$t" || fail "themes/$t is in the installation but not in release.env"
done

# ---- Same files as in dist/ (what was tested) -------------------------------------
if [[ $USE_DIST -eq 1 ]]; then
    echo "Compared with $DIST:"
    if [[ -f "$DIST/SHA256SUMS" ]]; then
        if out=$(cd "$KC_HOME" && sha256sum --quiet -c "$DIST/SHA256SUMS" 2>&1); then
            ok "all $(wc -l <"$DIST/SHA256SUMS") files have the same sha256 as the build"
        else
            fail "files differ from the build:"
            sed 's/^/          /' <<<"$out"
        fi
    else
        fail "no build for this release.env, run ./build.sh (or use --no-dist)"
    fi
fi

# ---- Runtime: has Keycloak loaded them? -------------------------------------------
if [[ -n "$URL" ]]; then
    echo "Runtime ($URL):"
    : "${KC_CHECK_SECRET:?set KC_CHECK_SECRET (the client secret for --client-id)}"
    [[ -n "$CLIENT_ID" ]] || die "--url requires --client-id"
    token=$(curl -sf "$URL/realms/master/protocol/openid-connect/token" \
        --data-urlencode grant_type=client_credentials \
        --data-urlencode "client_id=$CLIENT_ID" \
        --data-urlencode "client_secret=$KC_CHECK_SECRET" | jq -r .access_token) || token=""
    if [[ -z "$token" || "$token" == null ]]; then
        fail "could not get an admin token as $CLIENT_ID"
    else
        info=$(curl -sf -H "Authorization: Bearer $token" "$URL/admin/serverinfo") || info=""
        if [[ -z "$info" ]]; then
            fail "GET /admin/serverinfo failed"
        else
            sv=$(jq -r .systemInfo.version <<<"$info")
            [[ "$sv" == "$KEYCLOAK_VERSION" ]] && ok "server runs $sv" || fail "server runs $sv"
            while IFS=: read -r spi id; do
                if jq -e --arg s "$spi" --arg i "$id" '.providers[$s].providers | has($i)' <<<"$info" >/dev/null 2>&1; then
                    ok "$spi: $id"
                else
                    fail "$spi: $id is not loaded"
                fi
            done < <(expected_ids)
            # Every type (login, account, email, ...) the theme has a directory for must show up.
            while IFS='|' read -r _ _ tname; do
                for p in "$KC_HOME/themes/$tname"/*/theme.properties; do
                    [[ -e "$p" ]] || continue
                    ty=$(basename "$(dirname "$p")")
                    if jq -e --arg ty "$ty" --arg t "$tname" '(.themes[$ty] // []) | map(.name) | index($t)' <<<"$info" >/dev/null; then
                        ok "$ty theme $tname"
                    else
                        fail "$ty theme $tname does not show up in serverinfo"
                    fi
                done
            done < <(theme_lines)
            # PROVIDERS_IN_USE (set by test.sh): provider ids the database uses.
            all_ids=$(jq -r '.providers[].providers | keys[]' <<<"$info" | sort -u)
            missing=""
            for id in ${PROVIDERS_IN_USE:-}; do
                grep -qxF "$id" <<<"$all_ids" || missing+=" $id"
            done
            if [[ -n "${PROVIDERS_IN_USE:-}" ]]; then
                if [[ -z "$missing" ]]; then
                    ok "all $(wc -w <<<"$PROVIDERS_IN_USE") provider ids used by the database are present"
                else
                    fail "provider ids used in the database but not present:$missing"
                fi
            fi
            # THEMES_IN_USE (set by test.sh): "type:name ..." used by realms/clients.
            for ut in ${THEMES_IN_USE:-}; do
                ty=${ut%%:*} t=${ut#*:}
                if jq -e --arg ty "$ty" --arg t "$t" '(.themes[$ty] // []) | map(.name) | index($t)' <<<"$info" >/dev/null; then
                    ok "$ty theme $t (used in the database)"
                else
                    fail "$ty theme $t is used by a realm/client but missing from the installation"
                fi
            done
        fi
    fi
fi

# ---- Startup log ----------------------------------------------------------------
if [[ -n "$LOG" ]]; then
    echo "Log ($LOG):"
    bad=$(grep -E ' ERROR |ServiceConfigurationError|ClassNotFoundException|NoClassDefFoundError|NoSuchMethodError|AbstractMethodError|Failed to start' "$LOG" || true)
    if [[ -n "$bad" ]]; then
        fail "$(wc -l <<<"$bad") error lines:"
        head -20 <<<"$bad" | cut -c1-300 | sed 's/^/          /'
    else
        ok "no error lines"
    fi
    warns=$(grep -cE ' WARN ' "$LOG" || true)
    if [[ "$warns" -gt 0 ]]; then
        note "$warns WARN lines (read through them, they do not fail the check):"
        grep -E ' WARN ' "$LOG" | sed -E 's/^[0-9-]+ [0-9:,]+ //' | cut -c1-250 | sort | uniq -c | sort -rn | head -15 | sed 's/^/          /'
    fi
fi

# ---- Compared with the previous installation --------------------------------------
if [[ -n "$COMPARE" ]]; then
    echo "Compared with $COMPARE:"
    [[ -d "$COMPARE/providers" ]] || die "$COMPARE has no providers/"
    for f in "$COMPARE"/providers/*.jar; do
        [[ -e "$f" ]] || continue
        old=$(basename "$f")
        base=${old%.jar}; base=${base%-[0-9]*}   # with or without a version number in the name
        new=$(cd "$KC_HOME/providers" && ls "$base".jar "$base"-[0-9]*.jar 2>/dev/null | head -1 || true)
        if [[ -n "$new" ]]; then
            ok "$old -> $new"
        else
            fail "$old was in the previous installation but there is no $base-*.jar now"
        fi
    done
    for d in "$COMPARE"/themes/*/; do
        [[ -e "$d" ]] || continue
        t=$(basename "$d")
        [[ -d "$KC_HOME/themes/$t" ]] && ok "theme $t" || fail "theme $t was in the previous installation but is missing now"
    done
    # Config: compare only active options (not comments), and do not show values that may be secret.
    active() { grep -hvE '^\s*(#|$)' "$1" 2>/dev/null | sed -E 's/^([^=]*(password|secret)[^=]*=).*/\1***/I' | sort; }
    for f in "$COMPARE"/conf/*; do
        [[ -f "$f" ]] || continue
        n=$(basename "$f")
        [[ $n == keycloak.conf.old ]] && continue
        if [[ ! -e "$KC_HOME/conf/$n" ]]; then
            note "conf/$n was in the previous installation but not now"
        elif [[ $n == keycloak.conf ]]; then
            d=$(diff <(active "$f") <(active "$KC_HOME/conf/$n") || true)
            if [[ -n "$d" ]]; then
                note "conf/keycloak.conf, active options differ (< previous, > now):"
                grep '^[<>]' <<<"$d" | sed 's/^/          /'
            else
                ok "conf/keycloak.conf, same active options"
            fi
        elif ! cmp -s "$f" "$KC_HOME/conf/$n"; then
            note "conf/$n differs"
        fi
    done
fi

echo
if [[ $FAILS -gt 0 ]]; then
    echo "$FAILS failure(s)."
    exit 1
fi
echo "All ok."
