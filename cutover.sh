#!/usr/bin/env bash
# Switches production from the current Keycloak to a new, prepared installation, and back.
# Runs ON THE SERVER as root, preferably in tmux/screen so that a dropped SSH
# connection does not interrupt the switch halfway.
#
#   sudo ./cutover.sh --dry-run /opt/keycloak-26.8.2   checks only, changes nothing
#   sudo ./cutover.sh /opt/keycloak-26.8.2             stop, backup, switch symlink, start
#   sudo ./cutover.sh --rollback                       back to the previous directory and backup
#
# Assumes the new directory is prepared: unpacked, conf/ copied from the current
# installation and ./deploy.sh run against it (providers, themes, kc.sh build).
# KC_LINK must be a symlink, and the systemd service must start Keycloak through it.
#
# Cutover: checks -> stop the service -> pg_dump (backup) -> switch symlink -> start
# (= the migration) -> wait for /health/ready. If the start fails, rollback is offered.
#
# Rollback: stop -> rename the migrated database to <db>_failed_<time> (kept)
# -> create an empty database and restore the backup -> point the symlink back -> start.
# The backup is restored with --no-owner --no-acl: the owner becomes the database's
# previous owner, but any GRANTs to other roles are not restored.
#
# Settings from the environment (default):
#   KC_LINK=/opt/keycloak  KC_SERVICE=keycloak  KC_DB=keycloak
#   BACKUP_DIR=/var/backups/keycloak  START_TIMEOUT=600 (seconds)
#   HEALTH_URL=  (otherwise derived from the new keycloak.conf, management port)
#   ASSUME_YES=1 answers yes to all questions
set -euo pipefail
trap '' HUP

KC_LINK="${KC_LINK:-/opt/keycloak}"
KC_SERVICE="${KC_SERVICE:-keycloak}"
KC_DB="${KC_DB:-keycloak}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/keycloak}"
START_TIMEOUT="${START_TIMEOUT:-600}"
STATE="$BACKUP_DIR/cutover.state"

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }
ok()   { echo "  ok    $*"; }
step() { echo; echo "== $*"; }
confirm() {
    if [[ "${ASSUME_YES:-0}" -eq 1 ]]; then echo "$1 [y/N] y (ASSUME_YES)"; return 0; fi
    local a; read -r -p "$1 [y/N] " a </dev/tty; [[ "$a" == [yY] ]]
}
as() { local u="$1"; shift; runuser -u "$u" -- "$@"; }
psql_() { as postgres psql -d "${2:-postgres}" -v ON_ERROR_STOP=1 -Atqc "$1"; }
kc_version() { grep -oP 'Version \K\S+' "$1/version.txt" 2>/dev/null || true; }
db_version() {
    psql_ "select version from migration_model order by update_time desc, version desc limit 1" "$KC_DB"
}
# Active lines in keycloak.conf, secret values masked.
active_conf() { grep -hvE '^\s*(#|$)' "$1" 2>/dev/null | sed -E 's/^([^=]*(password|secret)[^=]*=).*/\1***/I' | sort; }
conf_get() { { grep -E "^\s*$2\s*=" "$1" 2>/dev/null || true; } | tail -1 | cut -d= -f2- | xargs; }

# Candidate health URLs based on a keycloak.conf.
health_urls() {
    if [[ -n "${HEALTH_URL:-}" ]]; then echo "$HEALTH_URL"; return; fi
    local conf="$1/conf/keycloak.conf" port rp
    port=$(conf_get "$conf" http-management-port); port=${port:-9000}
    rp=$(conf_get "$conf" http-management-relative-path)
    [[ -n "$rp" ]] || rp=$(conf_get "$conf" http-relative-path)
    rp=${rp%/}
    echo "http://127.0.0.1:$port$rp/health/ready"
    echo "https://127.0.0.1:$port$rp/health/ready"
}
health_ok() {
    local u
    for u in "$@"; do
        curl -skf -o /dev/null --max-time 5 "$u" && { echo "$u"; return 0; }
    done
    return 1
}
# Waits until the service answers on health, or fails/times out.
wait_ready() {
    local t0=$SECONDS u
    echo -n "  waiting for $KC_SERVICE (max $START_TIMEOUT s) "
    while (( SECONDS - t0 < START_TIMEOUT )); do
        if systemctl is-failed -q "$KC_SERVICE"; then echo " the service failed"; return 1; fi
        if u=$(health_ok "$@"); then echo " ready after $(( SECONDS - t0 )) s ($u)"; return 0; fi
        echo -n "."; sleep 5
    done
    echo " timeout"; return 1
}
stop_service() {
    systemctl stop "$KC_SERVICE"
    systemctl is-active -q "$KC_SERVICE" && die "$KC_SERVICE could not be stopped"
    ok "$KC_SERVICE stopped"
}

# ---- Rollback -------------------------------------------------------------------
do_rollback() {
    [[ -f "$STATE" ]] || die "Cannot find $STATE, do not know what to restore."
    # shellcheck source=/dev/null
    source "$STATE"
    [[ -f "$BACKUP" ]] || die "The backup $BACKUP does not exist."
    local cur failed
    cur=$(readlink -f "$KC_LINK")
    failed="${KC_DB}_failed_$(date +%Y%m%d_%H%M%S)"
    echo "Rollback according to $STATE (cutover $TIME):"
    echo "  symlink   $KC_LINK -> $PREV  (now $cur)"
    echo "  database  $KC_DB is renamed to $failed, the backup is restored into a new $KC_DB"
    echo "  backup    $BACKUP ($(du -h "$BACKUP" | cut -f1))"
    [[ "$cur" == "$NEW" || "$cur" == "$PREV" ]] || warn "$KC_LINK points to $cur, neither $NEW nor $PREV."
    confirm "Roll back?" || exit 1

    step "Stopping"
    stop_service
    step "Database"
    psql_ "select pg_terminate_backend(pid) from pg_stat_activity where datname = '$KC_DB' and pid <> pg_backend_pid()" >/dev/null
    psql_ "alter database \"$KC_DB\" rename to \"$failed\""
    ok "migrated database kept as $failed"
    as postgres createdb -T template0 -O "$OWNER" -E "$ENCODING" \
        --lc-collate="$COLLATE" --lc-ctype="$CTYPE" "$KC_DB"
    as postgres pg_restore -d "$KC_DB" --no-owner --no-acl --role="$OWNER" --exit-on-error <"$BACKUP" \
        || die "The restore failed. The database $failed is still there; $KC_DB is incomplete."
    ok "backup restored ($(db_version))"
    step "Symlink"
    ln -sfn "$PREV" "$KC_LINK"
    ok "$KC_LINK -> $(readlink "$KC_LINK")"
    step "Starting"
    systemctl start "$KC_SERVICE"
    mapfile -t urls < <(health_urls "$PREV")
    if wait_ready "${urls[@]}"; then
        mv "$STATE" "$STATE.rolledback-$(date +%Y%m%d-%H%M%S)"
        echo
        echo "Rollback done: $(kc_version "$PREV") is running again."
        echo "The migrated database is kept as $failed. Remove it when it is no longer needed:"
        echo "  sudo -u postgres dropdb $failed"
    else
        journalctl -u "$KC_SERVICE" -n 30 --no-pager || true
        die "The old installation did not start either. Read the log above."
    fi
}

# ---- Arguments ------------------------------------------------------------------
MODE=cutover NEW_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) MODE=dry ;;
        --rollback) MODE=rollback ;;
        -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
        -*) die "Unknown argument: $1" ;;
        *) NEW_ARG="$1" ;;
    esac
    shift
done
[[ $EUID -eq 0 ]] || die "Run as root: sudo $0 $*"
for c in runuser systemctl curl psql pg_dump pg_restore createdb; do
    command -v "$c" >/dev/null || die "$c not found"
done
if [[ $MODE == rollback ]]; then do_rollback; exit 0; fi
[[ -n "$NEW_ARG" ]] || die "Give the new directory, e.g. $0 --dry-run /opt/keycloak-26.8.2"

# ---- Checks (change nothing) --------------------------------------------------------
FAIL=0
bad() { echo "  FAIL  $*"; FAIL=1; }

step "Installations"
[[ -L "$KC_LINK" ]] || die "$KC_LINK is not a symlink."
PREV=$(readlink -f "$KC_LINK")
NEW=$(readlink -f "$NEW_ARG")
[[ -d "$NEW" ]] || die "$NEW does not exist."
[[ "$NEW" != "$PREV" ]] || die "$KC_LINK already points to $NEW."
PV=$(kc_version "$PREV"); NV=$(kc_version "$NEW")
[[ -n "$PV" && -n "$NV" ]] || die "Cannot find version.txt in $PREV or $NEW."
echo "  now  $KC_LINK -> $PREV ($PV)"
echo "  new  $NEW ($NV)"
if [[ "$(printf '%s\n%s\n' "$PV" "$NV" | sort -V | head -1)" != "$PV" ]]; then
    die "$NV is older than $PV. Downgrades are not supported (the database cannot go back without a backup)."
fi

step "Prepared by deploy.sh"
if [[ -d "$NEW/.deploy-prev" ]]; then ok "deploy.sh has deployed providers/ and themes/"
else bad "$NEW/.deploy-prev is missing: run ./deploy.sh against $NEW first"; fi
bsp="$NEW/lib/quarkus/build-system.properties"
newer=$(find "$NEW/providers" "$NEW/themes" "$NEW/conf" -newer "$bsp" -type f -print -quit 2>/dev/null || true)
if [[ ! -f "$bsp" ]]; then bad "$bsp is missing: kc.sh build has not been run"
elif [[ -n "$newer" ]]; then bad "$newer changed after the last kc.sh build: run ./deploy.sh again (or kc.sh build)"
else ok "kc.sh build run after the last change in providers/, themes/ and conf/"; fi
echo "  providers: $(cd "$NEW/providers" && ls ./*.jar 2>/dev/null | sed 's#^\./##' | xargs)"
echo "  themes:    $(cd "$NEW/themes" && ls -d ./*/ 2>/dev/null | sed 's#^\./##; s#/$##' | xargs)"

step "Ownership"
for d in . conf providers themes lib/quarkus data; do
    [[ -e "$PREV/$d" ]] || continue
    [[ "$d" == data && ! -e "$NEW/data" ]] && continue   # created on first start
    o=$(stat -c %U:%G "$PREV/$d"); n=$(stat -c %U:%G "$NEW/$d" 2>/dev/null || echo missing)
    if [[ "$o" == "$n" ]]; then ok "$d ($n)"
    else bad "$d is owned by $n, in $PREV by $o (chown -R --reference=$PREV $NEW ?)"; fi
done

step "Configuration"
[[ -f "$NEW/conf/keycloak.conf" ]] || bad "$NEW/conf/keycloak.conf is missing"
missing=$(cd "$PREV/conf" && find . -type f ! -name README.md | sed 's#^\./##' | while read -r f; do
    [[ -e "$NEW/conf/$f" ]] || echo "$f"; done)
if [[ -n "$missing" ]]; then bad "in $PREV/conf but not in $NEW/conf: $(xargs <<<"$missing")"
else ok "all files in the old conf/ exist in the new one"; fi
confdiff=$(diff <(active_conf "$PREV/conf/keycloak.conf") <(active_conf "$NEW/conf/keycloak.conf") | grep '^[<>]' || true)
if [[ -z "$confdiff" ]]; then ok "keycloak.conf: same active options"
else echo "  --    keycloak.conf differs (< now, > new), review:"; sed 's/^/          /' <<<"$confdiff"; fi

step "systemd ($KC_SERVICE)"
unit=$(systemctl cat "$KC_SERVICE" 2>/dev/null) || die "Cannot find the service $KC_SERVICE."
exec_line=$(grep -E '^\s*ExecStart=' <<<"$unit" | tail -1)
if grep -qF "$KC_LINK/" <<<"$exec_line"; then ok "${exec_line## }"
else bad "ExecStart does not go through $KC_LINK/: $exec_line"; fi
if grep -qF "$PREV" <<<"$unit"; then bad "the service refers to $PREV directly: $(grep -F "$PREV" <<<"$unit" | xargs)"; fi
systemctl is-active -q "$KC_SERVICE" && ok "running now" || warn "$KC_SERVICE is not running right now."

step "Health"
mapfile -t urls < <(health_urls "$NEW")
if u=$(health_ok "${urls[@]}"); then ok "the current instance answers on $u"
elif [[ "$(conf_get "$NEW/conf/keycloak.conf" health-enabled)" == true || -n "${HEALTH_URL:-}" ]]; then
    warn "the current instance does not answer on ${urls[0]}, but the new one has health enabled. It is checked after the start."
else
    bad "no health endpoint: set health-enabled=true in $NEW/conf/keycloak.conf (and run deploy.sh again) or HEALTH_URL"
fi

step "Database ($KC_DB)"
dbv=$(db_version) || die "Cannot read migration_model in $KC_DB."
[[ "$dbv" == "$PV" ]] && ok "migration_model $dbv" || warn "migration_model is $dbv, the current installation is $PV."
size=$(psql_ "select pg_database_size('$KC_DB')")
mkdir -p -m 700 "$BACKUP_DIR"
avail=$(df -B1 --output=avail "$BACKUP_DIR" | tail -1)
if (( avail > 2 * size )); then ok "room for a backup in $BACKUP_DIR ($(numfmt --to=iec "$avail") free, database $(numfmt --to=iec "$size"))"
else bad "not enough room in $BACKUP_DIR"; fi
[[ ! -f "$STATE" ]] || warn "$STATE exists from an earlier cutover and will be overwritten."

echo
[[ $FAIL -eq 0 ]] || die "The checks failed. Nothing has been changed."
if [[ $MODE == dry ]]; then echo "Dry run: all checks ok, nothing changed."; exit 0; fi

# ---- Cutover --------------------------------------------------------------------
echo "Next: stop $KC_SERVICE, back up $KC_DB, $KC_LINK -> $NEW, start (migration $PV -> $NV)."
[[ -z "$confdiff" ]] || echo "Note: keycloak.conf differs, see above."
confirm "Go ahead with the cutover?" || exit 1

step "Stopping"
stop_service

step "Backup"
TS=$(date +%Y%m%d-%H%M%S)
BACKUP="$BACKUP_DIR/$KC_DB-$PV-$TS.dump"
if ! ( umask 077; as postgres pg_dump -Fc -d "$KC_DB" >"$BACKUP" ) || ! pg_restore --list "$BACKUP" >/dev/null; then
    systemctl start "$KC_SERVICE"
    die "The backup failed. $KC_SERVICE started again with $PV, nothing else changed."
fi
ok "$BACKUP ($(du -h "$BACKUP" | cut -f1))"
IFS='|' read -r OWNER ENCODING COLLATE CTYPE < <(psql_ "select pg_get_userbyid(datdba), pg_encoding_to_char(encoding), datcollate, datctype from pg_database where datname = '$KC_DB'" | tr -d '\n'; echo)
{
    printf 'PREV=%q\nNEW=%q\nBACKUP=%q\nTIME=%q\n' "$PREV" "$NEW" "$BACKUP" "$TS"
    printf 'OWNER=%q\nENCODING=%q\nCOLLATE=%q\nCTYPE=%q\n' "$OWNER" "$ENCODING" "$COLLATE" "$CTYPE"
} >"$STATE"
chmod 600 "$STATE"

step "Symlink"
ln -sfn "$NEW" "$KC_LINK"
ok "$KC_LINK -> $(readlink "$KC_LINK")"

step "Starting $NV (the migration happens now)"
systemctl start "$KC_SERVICE"
if wait_ready "${urls[@]}"; then
    dbv=$(db_version || echo "?")
    [[ "$dbv" == "$NV" ]] && ok "migration_model $dbv" || warn "migration_model is $dbv, expected $NV."
    echo
    echo "Done: $KC_LINK -> $NEW ($NV)."
    echo "Log in and test (admin console, your clients, identity providers, user federation)."
    echo "Backup: $BACKUP. Back to $PV if needed: sudo $0 --rollback"
else
    journalctl -u "$KC_SERVICE" -n 40 --no-pager || true
    echo
    warn "$NV did not come up. The log is above, more with: journalctl -u $KC_SERVICE"
    if confirm "Roll back to $PV now?"; then do_rollback; else
        echo "No rollback. Do it later with: sudo $0 --rollback"; exit 1
    fi
fi
