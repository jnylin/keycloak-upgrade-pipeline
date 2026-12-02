#!/usr/bin/env bash
# Checks that a Keycloak installation has the providers and themes listed in release.env.
#
#   ./check.sh [--kc-home DIR]                 static: files, sha256, META-INF/services, themes
#              [--url URL --client-id ID]      runtime: /admin/serverinfo, login and error pages
#                                              (secret in $KC_CHECK_SECRET)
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
        -h|--help)   sed -n '2,12p' "$0"; exit 0 ;;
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

# ---- Rendered pages (called from the runtime section) ------------------------------
# A theme can be loaded and still fail to render, e.g. a template.ftl copied from an
# older Keycloak. For every realm and client whose login theme is in release.env,
# fetch the login page and the error page and check that they render with the theme.
PKCE_CHALLENGE=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM   # any valid S256 challenge

# GET $1 without following redirects. Body in $PAGE_BODY, prints "status location".
fetch_page() {
    curl -s --max-time 30 -o "$PAGE_BODY" -w '%{http_code} %{redirect_url}\n' "$1" || echo "000 "
}

# Reads a client (JSON) on stdin, prints a redirect_uri Keycloak accepts for it, or nothing.
# $1 = Keycloak's base URL as the realm's issuer gives it (relative URIs resolve against it).
redirect_uri_for() {
    jq -r --arg base "$1" '
        (if (.rootUrl // "") | test("^https?://") then .rootUrl else $base end) as $root
        | [.redirectUris[]?
           | if . == "*" then "/" else . end
           | sub("\\*$"; "")
           | select(contains("*") or startswith("+") | not)
           | if startswith("/") then $root + . else . end
           | select(test("^https?://"))]
        | first // empty'
}

# $1 realm, $2 client JSON, $3 theme, $4 label. Login page: 200 and the theme's resources.
check_login_page() {
    local realm=$1 client=$2 theme=$3 label=$4 issuer base redirect cid url st loc
    issuer=$(curl -sf --max-time 30 "$URL/realms/$realm/.well-known/openid-configuration" | jq -r .issuer) || issuer=""
    base=${issuer%/realms/*}
    redirect=$(redirect_uri_for "$base" <<<"$client")
    cid=$(jq -r .clientId <<<"$client")
    if [[ -z "$redirect" ]]; then
        note "$label: client $cid has no usable redirect URI, login page not checked"
        return
    fi
    url="$URL/realms/$realm/protocol/openid-connect/auth?response_type=code&scope=openid"
    url+="&client_id=$(jq -rn --arg v "$cid" '$v|@uri')&redirect_uri=$(jq -rn --arg v "$redirect" '$v|@uri')"
    url+="&code_challenge=$PKCE_CHALLENGE&code_challenge_method=S256"
    read -r st loc < <(fetch_page "$url")
    if [[ $st == 200 ]] && grep -qF "/login/$theme/" "$PAGE_BODY"; then
        ok "$label: login page renders with $theme"
    elif [[ $st == 200 ]]; then
        fail "$label: login page renders, but not with $theme"
    elif [[ $st == 30[1237] ]]; then
        note "$label: login redirects to ${loc%%\?*} (e.g. an identity provider redirector), not checked"
    else
        fail "$label: login page gives HTTP $st (a template error shows up in Keycloak's log)"
    fi
}

# $1 realm, $2 theme. Error page for an unknown client: 400 and the theme's resources.
check_error_page() {
    local realm=$1 theme=$2 st loc
    read -r st loc < <(fetch_page "$URL/realms/$realm/protocol/openid-connect/auth?response_type=code&client_id=keycloak-upgrade-pipeline-no-such-client&redirect_uri=x")
    if [[ $st == 400 ]] && grep -qF "/login/$theme/" "$PAGE_BODY"; then
        ok "realm $realm: error page renders with $theme"
    else
        fail "realm $realm: error page gives HTTP $st$(grep -qF "/login/$theme/" "$PAGE_BODY" || echo ", without $theme")"
    fi
}

# $1 = admin token.
check_pages() {
    local token=$1 ours="" t realms realm rtheme clients client cid n=0
    while IFS='|' read -r _ _ t; do
        [[ -d "$KC_HOME/themes/$t/login" ]] && ours+=" $t"
    done < <(theme_lines)
    [[ -n "$ours" ]] || return 0
    echo "Pages:"
    PAGE_BODY=$(mktemp)
    realms=$(curl -sf -H "Authorization: Bearer $token" "$URL/admin/realms") \
        || { fail "GET /admin/realms failed"; rm -f "$PAGE_BODY"; return; }
    while IFS=$'\t' read -r realm rtheme; do
        clients=$(curl -sf -H "Authorization: Bearer $token" "$URL/admin/realms/$realm/clients?max=100000") \
            || { fail "realm $realm: GET clients failed"; continue; }
        if [[ -n "$rtheme" && " $ours " == *" $rtheme "* ]]; then
            n=$((n + 1))
            check_error_page "$realm" "$rtheme"
            # Login page via account-console, else the first OIDC client with the browser flow.
            client=$(jq -c '[.[] | select(.enabled and .protocol == "openid-connect" and .standardFlowEnabled
                               and (.bearerOnly | not) and ((.attributes.login_theme // "") == ""))]
                            | (map(select(.clientId == "account-console")) + .) | first // empty' <<<"$clients")
            if [[ -n "$client" ]]; then
                check_login_page "$realm" "$client" "$rtheme" "realm $realm"
            else
                note "realm $realm: no OIDC client with the browser flow, login page not checked"
            fi
        fi
        # Clients with a login theme of their own.
        while IFS= read -r client; do
            t=$(jq -r .attributes.login_theme <<<"$client")
            [[ -n "$t" && " $ours " == *" $t "* ]] || continue
            n=$((n + 1))
            cid=$(jq -r .clientId <<<"$client")
            if [[ $(jq -r .protocol <<<"$client") != openid-connect ]]; then
                note "realm $realm, client $cid: $(jq -r .protocol <<<"$client") client, login page not checked"
            else
                check_login_page "$realm" "$client" "$t" "realm $realm, client $cid"
            fi
        done < <(jq -c '.[] | select(.enabled and (.attributes.login_theme // "") != "")' <<<"$clients")
    done < <(jq -r '.[] | select(.enabled) | [.realm, (.loginTheme // "")] | @tsv' <<<"$realms")
    [[ $n -gt 0 ]] || note "no enabled realm or client uses a login theme from release.env"
    rm -f "$PAGE_BODY"
}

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
            check_pages "$token"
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
