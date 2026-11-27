#!/usr/bin/env bash
# Tests the release in release.env locally, including the database migration:
#   1. builds providers + themes (build.sh)
#   2. copies KC_DIST to work/ and adds the build + conf/keycloak.conf
#   3. starts PostgreSQL in Docker and restores the production dump
#   4. measures the database, starts Keycloak (= migration), measures again and compares
#   5. creates a temporary admin, restarts and runs check.sh (files, serverinfo, log)
#   6. writes a report in work/ and, if everything passes, the .tested stamp deploy.sh requires
#
#   ./test.sh                         the full test
#   ./test.sh --dump file.dump        another dump than PROD_DUMP
#   ./test.sh --compare /opt/keycloak-26.6.3   also check against the previous installation
#   ./test.sh --keep                  keep Keycloak and the database running for manual testing
#   ./test.sh --stop                  stop what --keep left running
#   ./test.sh --skip-build            use the existing build in dist/
#   ./test.sh -c file.conf            other config, default deploy.conf
set -euo pipefail
source "$(dirname "$0")/lib.sh"

DUMP="" COMPARE="" KEEP=0 SKIP_BUILD=0 STOP=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dump)       DUMP="$2"; shift ;;
        --compare)    COMPARE="$2"; shift ;;
        --keep)       KEEP=1 ;;
        --stop)       STOP=1 ;;
        --skip-build) SKIP_BUILD=1 ;;
        -c)           CONF="$2"; shift ;;
        -h|--help)    sed -n '2,16p' "$0"; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
    shift
done
load_config

PG_CT="${PG_CONTAINER:-kc-upgrade-test-pg}"
KC_WORK="$WORK_DIR/keycloak-$KEYCLOAK_VERSION"
PIDFILE="$WORK_DIR/kc.pid"
HTTP_URL="http://localhost:$TEST_HTTP_PORT"
READY_URL="http://127.0.0.1:$TEST_MGMT_PORT/health/ready"

stop_kc() {
    local pid
    pid=$(cat "$PIDFILE" 2>/dev/null || true)
    # kc.sh starts java as a child process: kill the whole process group (setsid in start_kc).
    if [[ -n "$pid" ]] && kill -0 -- "-$pid" 2>/dev/null; then
        kill -- "-$pid" 2>/dev/null || true
        for _ in $(seq 60); do kill -0 -- "-$pid" 2>/dev/null || break; sleep 1; done
        kill -9 -- "-$pid" 2>/dev/null || true
    fi
    rm -f "$PIDFILE"
}
stop_pg() { docker rm -f "$PG_CT" >/dev/null 2>&1 || true; }

if [[ $STOP -eq 1 ]]; then
    stop_kc; stop_pg; echo "Stopped."; exit 0
fi

DUMP="${DUMP:-${PROD_DUMP:-}}"
[[ -n "$DUMP" ]] || die "No dump. Set PROD_DUMP in deploy.conf or use --dump (pg_dump -Fc from production, sanitized)."
[[ -r "$DUMP" ]] || die "Cannot read $DUMP"
for c in docker jq curl unzip java; do command -v "$c" >/dev/null || die "$c not found"; done
docker info >/dev/null 2>&1 || die "docker is not running (or you lack permission)"

mkdir -p "$WORK_DIR"
REPORT="$WORK_DIR/report-$KEYCLOAK_VERSION-$RELEASE_HASH.txt"
exec > >(tee "$REPORT") 2>&1
echo "Test of release $KEYCLOAK_VERSION ($RELEASE_HASH), $(date -Iseconds)"
PIPELINE_AT_START=$(pipeline_sha256)
echo "Pipeline: $(pipeline_version) in $ROOT, config: $CFG"
echo "Dump: $DUMP ($(stat -c '%y' "$DUMP" | cut -d. -f1), $(du -h "$DUMP" | cut -f1))"
echo

cleanup() {
    local rc=$?
    if [[ $KEEP -eq 1 && $rc -eq 0 ]]; then return; fi
    stop_kc
    stop_pg
    [[ $rc -eq 0 ]] || echo "Test interrupted/failed (code $rc). Report: $REPORT"
}
trap cleanup EXIT
trap 'echo; echo "Interrupted." >&2; exit 130' INT

# Nothing left over from an earlier run.
stop_kc
stop_pg
rm -f "$CFG/.tested"

# ---- 1. Build ----------------------------------------------------------------
if [[ $SKIP_BUILD -eq 0 ]]; then
    echo "== Build"
    "$ROOT/build.sh" ${CONF:+-c "$CONF"}
    echo
fi
[[ -f "$DIST/SHA256SUMS" ]] || die "No build in $DIST, run without --skip-build"

# ---- 2. Working copy of Keycloak --------------------------------------------------
echo "== Keycloak working copy: $KC_WORK"
rm -rf "$KC_WORK"
mkdir -p "$KC_WORK"
if [[ -f "$KC_DIST" ]]; then
    tar -xzf "$KC_DIST" -C "$KC_WORK" --strip-components=1
else
    [[ -x "$KC_DIST/bin/kc.sh" ]] || die "KC_DIST=$KC_DIST is not a Keycloak directory/tarball"
    (cd "$KC_DIST" && tar -c --exclude=./data --exclude='./providers/*.jar' --exclude='./themes/*/' .) \
        | tar -x -C "$KC_WORK"
fi
cp -a "$DIST/providers/." "$KC_WORK/providers/"
cp -a "$DIST/themes/." "$KC_WORK/themes/"
# Production config, minus what test.sh controls with environment variables (which take
# precedence) and minus paths to files that only exist on the server.
sed -E \
    -e 's/^\s*((db-url|db-username|db-password|db-schema|hostname|https-|http-port|http-host|http-management|proxy|log-file|cache)[a-z-]*\s*=.*)/# [test.sh] \1/' \
    -e 's|^\s*([a-z0-9-]+\s*=\s*/.*)|# [test.sh] \1|' \
    "$CFG/conf/keycloak.conf" >"$KC_WORK/conf/keycloak.conf"
echo "  $(grep -c '^\# \[test.sh\]' "$KC_WORK/conf/keycloak.conf" || true) lines in conf/keycloak.conf overridden for the test"

PG_PASS=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
export KC_DB=postgres
export KC_DB_URL="jdbc:postgresql://127.0.0.1:$TEST_PG_PORT/keycloak"
export KC_DB_USERNAME=keycloak
export KC_DB_PASSWORD="$PG_PASS"
export KC_DB_SCHEMA="$DB_SCHEMA"
export KC_HOSTNAME="$HTTP_URL"
export KC_HTTP_ENABLED=true
export KC_HTTP_HOST=127.0.0.1
export KC_HTTP_PORT="$TEST_HTTP_PORT"
export KC_HTTP_MANAGEMENT_PORT="$TEST_MGMT_PORT"
export KC_HEALTH_ENABLED=true
# No clustering: the dump contains the production nodes' addresses in JGROUPS_PING.
export KC_CACHE=local
unset KC_HTTPS_CERTIFICATE_FILE KC_HTTPS_CERTIFICATE_KEY_FILE KC_PROXY_HEADERS KC_BOOTSTRAP_ADMIN_USERNAME KC_BOOTSTRAP_ADMIN_PASSWORD
echo

# ---- 3. PostgreSQL with the production dump -----------------------------------------
echo "== PostgreSQL ($PG_IMAGE) on 127.0.0.1:$TEST_PG_PORT"
docker run -d --name "$PG_CT" \
    -e POSTGRES_USER=keycloak -e POSTGRES_PASSWORD="$PG_PASS" -e POSTGRES_DB=keycloak \
    -p "127.0.0.1:$TEST_PG_PORT:5432" "$PG_IMAGE" >/dev/null
for _ in $(seq 60); do
    docker exec "$PG_CT" pg_isready -U keycloak -d keycloak -q 2>/dev/null && break
    sleep 1
done
sleep 2  # the postgres image restarts the server after init
for _ in $(seq 30); do
    docker exec "$PG_CT" psql -U keycloak -d keycloak -Atqc 'select 1' >/dev/null 2>&1 && break
    sleep 1
done
psql_() { docker exec -i "$PG_CT" psql -U keycloak -d keycloak -v ON_ERROR_STOP=1 -Atq "$@"; }
sql() {  # without -i: must not eat stdin inside while-read loops
    docker exec "$PG_CT" psql -U keycloak -d keycloak -v ON_ERROR_STOP=1 -Atq -c "set search_path to $DB_SCHEMA; $1"
}

t0=$(date +%s)
if [[ "$(head -c 5 "$DUMP")" == PGDMP ]]; then
    restore_log="$WORK_DIR/restore.log"
    if ! docker exec -i "$PG_CT" pg_restore --no-owner --no-acl -U keycloak -d keycloak <"$DUMP" >"$restore_log" 2>&1; then
        echo "  pg_restore reported errors:"; tail -20 "$restore_log" | sed 's/^/    /'
        die "Restoring the dump failed (same major version in PG_IMAGE as in production?)"
    fi
else
    psql_ <"$DUMP" >/dev/null || die "Restoring the SQL dump failed"
fi
echo "  dump restored in $(( $(date +%s) - t0 )) s"
sql "select 1 from migration_model limit 1" >/dev/null 2>&1 \
    || die "No Keycloak database found in schema $DB_SCHEMA (set DB_SCHEMA?)"
sql "do \$\$ begin if to_regclass('jgroups_ping') is not null then truncate jgroups_ping; end if; end \$\$" >/dev/null
echo

# Key figures before and after the migration. Lines are "name=value".
measure() {
    local spi id
    echo "migration_model=$(sql "select version from migration_model order by update_time desc, version desc limit 1")"
    echo "realms=$(sql "select count(*) from realm")"
    echo "info:clients=$(sql "select count(*) from client")"
    echo "users=$(sql "select count(*) from user_entity")"
    echo "groups=$(sql "select count(*) from keycloak_group")"
    echo "info:roles=$(sql "select count(*) from keycloak_role")"
    echo "identity_providers=$(sql "select count(*) from identity_provider")"
    echo "info:components=$(sql "select count(*) from component")"
    echo "info:protocol_mappers=$(sql "select count(*) from protocol_mapper")"
    while IFS=: read -r spi id; do
        echo "uses:$id=$(sql "select (select count(*) from protocol_mapper where protocol_mapper_name='$id')
                                + (select count(*) from identity_provider_mapper where idp_mapper_name='$id')
                                + (select count(*) from component where provider_id='$id')
                                + (select count(*) from authentication_execution where authenticator='$id')")"
    done < <(expected_ids)
}

# ---- 4. Migration ---------------------------------------------------------------
echo "== Before migration"
BEFORE=$(measure)
sed 's/^/  /' <<<"$BEFORE"
echo

start_kc() {  # $1 = log file
    # Own process group (setsid), so that stop_kc reaches the java process kc.sh starts.
    # cd separately: otherwise $! becomes a subshell instead of kc.sh.
    (cd "$KC_WORK" || exit 1; setsid bin/kc.sh start --optimized >"$1" 2>&1 </dev/null & echo $! >"$PIDFILE")
    local pid t
    pid=$(cat "$PIDFILE")
    for t in $(seq 600); do
        if curl -sf "$READY_URL" >/dev/null 2>&1; then
            echo "  ready after $t s"
            return 0
        fi
        if ! kill -0 -- "-$pid" 2>/dev/null; then
            sleep 2  # let the log finish writing
            echo "  Keycloak died. Errors in $1:"
            grep -E ' ERROR |Caused by' "$1" | cut -c1-400 | head -20 | sed 's/^/    /'
            echo "  Last lines of the PostgreSQL log:"
            docker logs --tail 15 "$PG_CT" 2>&1 | sed 's/^/    /'
            return 1
        fi
        sleep 1
    done
    echo "  Keycloak was not ready within 10 minutes. See $1"
    return 1
}

echo "== kc.sh build"
(cd "$KC_WORK" && bin/kc.sh build >"$WORK_DIR/build.log" 2>&1) \
    || { tail -30 "$WORK_DIR/build.log"; die "kc.sh build failed"; }
grep -E 'WARN|ERROR' "$WORK_DIR/build.log" | sed 's/^/  /' || true
echo "  ok"
echo

echo "== Start 1 (migration), log: $WORK_DIR/start-migrate.log"
start_kc "$WORK_DIR/start-migrate.log" || die "Keycloak did not start against the migrated database"
stop_kc
echo

echo "== After migration"
AFTER=$(measure)
MIGRATION_FAILS=0
while IFS='=' read -r k before; do
    after=$(grep -m1 "^$k=" <<<"$AFTER" | cut -d= -f2-)
    if [[ $k == migration_model ]]; then
        if [[ "$after" == "$KEYCLOAK_VERSION" ]]; then
            printf '  ok    %-45s %s -> %s\n' "$k" "$before" "$after"
        else
            printf '  FAIL  %-45s %s -> %s (expected %s)\n' "$k" "$before" "$after" "$KEYCLOAK_VERSION"
            MIGRATION_FAILS=$((MIGRATION_FAILS + 1))
        fi
    elif [[ $k == info:* ]]; then
        # The migration legitimately adds default roles, client scopes etc.
        printf '  --    %-45s %s -> %s\n' "${k#info:}" "$before" "$after"
    elif [[ "$before" == "$after" ]]; then
        printf '  ok    %-45s %s\n' "$k" "$after"
    else
        printf '  FAIL  %-45s %s -> %s\n' "$k" "$before" "$after"
        MIGRATION_FAILS=$((MIGRATION_FAILS + 1))
    fi
done <<<"$BEFORE"
echo

# ---- 5. Temporary admin + check.sh --------------------------------------------------
CHECK_CLIENT="release-check-$RELEASE_HASH-$$"
KC_CHECK_SECRET=$(head -c 24 /dev/urandom | base64 | tr -d '/+=')
export KC_CHECK_SECRET
echo "== Temporary admin client $CHECK_CLIENT (only in the test database)"
(cd "$KC_WORK" && bin/kc.sh bootstrap-admin service --no-prompt --optimized \
    --client-id "$CHECK_CLIENT" --client-secret:env KC_CHECK_SECRET >"$WORK_DIR/bootstrap-admin.log" 2>&1) \
    || { tail -20 "$WORK_DIR/bootstrap-admin.log"; die "bootstrap-admin failed"; }
if [[ $KEEP -eq 1 ]]; then
    ADMIN_PASS=$(head -c 12 /dev/urandom | base64 | tr -d '/+=')
    export ADMIN_PASS
    (cd "$KC_WORK" && bin/kc.sh bootstrap-admin user --no-prompt --optimized \
        --username "tmp-admin-$$" --password:env ADMIN_PASS >>"$WORK_DIR/bootstrap-admin.log" 2>&1) \
        || warn "could not create a temporary admin user"
    # The admin console in master may be bound to a passkey flow. Passkeys only work for
    # the server's domain, not localhost, so the binding is removed in the test database
    # and the console uses the realm's browser flow (password). The flow itself stays.
    unbound=$(sql "with d as (delete from client_auth_flow_bindings b using client c, realm r
                   where c.id = b.client_id and r.id = c.realm_id and r.name = 'master'
                     and c.client_id = 'security-admin-console' and b.binding_name = 'browser'
                   returning b.flow_id)
                   select f.alias from d join authentication_flow f on f.id = d.flow_id")
    [[ -z "$unbound" ]] || echo "  the admin console in master uses the browser flow instead of '$unbound' (only in the test database)"
fi
echo

echo "== Start 2, log: $WORK_DIR/start.log"
start_kc "$WORK_DIR/start.log" || die "Keycloak did not start after bootstrap-admin"
cat "$WORK_DIR/start-migrate.log" "$WORK_DIR/start.log" >"$WORK_DIR/all.log"
echo

# Themes used by realms and clients in the dump (type:name), checked by check.sh.
THEMES_IN_USE=$(sql "select distinct t from (
      select 'login:'   || login_theme   as t from realm where coalesce(login_theme, '')   <> ''
union select 'account:' || account_theme      from realm where coalesce(account_theme, '') <> ''
union select 'admin:'   || admin_theme        from realm where coalesce(admin_theme, '')   <> ''
union select 'email:'   || email_theme        from realm where coalesce(email_theme, '')   <> ''
union select 'login:'   || value              from client_attributes
                                              where name = 'login_theme' and coalesce(value, '') <> ''
) x order by 1" | xargs)
export THEMES_IN_USE
# Provider ids the database uses (flows, mappers, IdPs, components), checked by check.sh.
PROVIDERS_IN_USE=$(sql "select distinct id from (
      select authenticator as id from authentication_execution
union select protocol_mapper_name  from protocol_mapper
union select idp_mapper_name       from identity_provider_mapper
union select provider_id           from identity_provider
union select provider_id           from component
union select value                 from realm_events_listeners
) x where coalesce(id, '') <> '' order by 1" | xargs)
export PROVIDERS_IN_USE

echo "== check.sh"
CHECK_RC=0
"$ROOT/check.sh" ${CONF:+-c "$CONF"} --kc-home "$KC_WORK" --url "$HTTP_URL" --client-id "$CHECK_CLIENT" \
    --log "$WORK_DIR/all.log" ${COMPARE:+--compare "$COMPARE"} || CHECK_RC=$?
echo

# ---- 6. Result ------------------------------------------------------------------
if [[ $MIGRATION_FAILS -gt 0 || $CHECK_RC -ne 0 ]]; then
    echo "RESULT: FAILED ($MIGRATION_FAILS in the migration, check.sh code $CHECK_RC). No stamp written."
    echo "Report: $REPORT"
    exit 1
fi

[[ "$(pipeline_sha256)" == "$PIPELINE_AT_START" ]] \
    || die "The pipeline scripts changed while the test was running. No stamp written, run ./test.sh again."
{
    echo "KEYCLOAK_VERSION=$KEYCLOAK_VERSION"
    echo "RELEASE_ENV_SHA256=$(sha256sum "$CFG/release.env" | cut -d' ' -f1)"
    echo "DIST_SUMS_SHA256=$(sha256sum "$DIST/SHA256SUMS" | cut -d' ' -f1)"
    echo "GIT_HEAD=$(git -C "$CFG" rev-parse HEAD 2>/dev/null || echo none)"
    echo "PIPELINE_SHA256=$PIPELINE_AT_START"
    printf 'PIPELINE_VERSION=%q\n' "$(pipeline_version)"
    printf 'DUMP=%q\n' "$(basename "$DUMP"), $(date -d "@$(stat -c %Y "$DUMP")" '+%F %R')"
    echo "TESTED_AT=$(date +%s)"
} >"$CFG/.tested"
echo "RESULT: OK. Stamp written ($CFG/.tested). Report: $REPORT"

if [[ $KEEP -eq 1 ]]; then
    echo
    echo "Keycloak and the database keep running (--keep):"
    echo "  Admin console: $HTTP_URL/admin/  user tmp-admin-$$  password $ADMIN_PASS"
    echo "  Database:      docker exec -it $PG_CT psql -U keycloak keycloak"
    echo "  Stop:          ./test.sh --stop"
fi
