# keycloak-upgrade-pipeline

Bash scripts for upgrading a self-hosted Keycloak that runs your own providers
and themes, **without finding out in production that something broke**.

Every release is built from pinned refs, then tested locally against a
sanitized copy of the production database: the real migration runs, the key
figures before and after are compared, and Keycloak is asked which providers
and themes it actually loaded. Only a release that has passed this exact test
can be deployed. The cutover on the server takes a database backup first and
can roll back with one command.

Nothing is automatic. Every step is run by a person, and every step refuses
to continue if the previous one has not passed.

```mermaid
flowchart LR
    R[release.env<br/>pinned versions] --> B[build.sh<br/>jars + themes]
    D[(sanitized<br/>prod dump)] --> T
    B --> T[test.sh<br/>migrate + check]
    T -->|.tested stamp| P[deploy.sh<br/>to new directory]
    P --> C[cutover.sh<br/>backup, switch, start]
    C -.->|on failure| RB[cutover.sh --rollback]
```

## What it checks

- **Build** (`build.sh`): each provider is built from *committed* content
  (`git archive` + `mvn package` with tests), never from a working tree. The
  build stops if a provider's `pom.xml` targets a different Keycloak version
  than the release. External jars are pinned by sha256.
- **Migration** (`test.sh`): counts realms, users, groups and identity
  providers, plus how often each of your providers is used (mappers, flows,
  components), before and after the migration. They must be unchanged, and
  `migration_model` must be the new version.
- **Installation** (`check.sh`, also usable on its own):
  - every jar is present and every class in `META-INF/services` exists in it
  - the files are byte-identical to the tested build
  - every expected provider id and theme shows up in `/admin/serverinfo`
  - every provider id and theme the database *uses* exists in the new version
  - for every realm and client whose login theme is in `release.env`, the
    login page and the error page render with that theme (a template copied
    from an older Keycloak fails here with HTTP 500, not in production)
  - the startup log has no errors (`ClassNotFoundException`, `NoSuchMethodError`, ...)
  - with `--compare`: nothing has disappeared since the previous installation
- **Deploy** (`deploy.sh`) refuses if:
  - there is no passing test for exactly this `release.env` and this build
  - the test is older than `TEST_MAX_AGE_DAYS`
  - `release.env` is not committed
  - a ref has not been pushed to `GIT_BASE`
  - the target is the installation that is running right now
  - the scripts have changed since the test (the stamp records their sha256)
- **Cutover** (`cutover.sh`, on the server) checks ownership, `conf/`, that
  `kc.sh build` ran after the last change, that systemd starts Keycloak via the
  symlink, and that there is room for the backup. Then it stops the service,
  takes a `pg_dump`, switches the symlink, starts (= the migration) and waits for
  `/health/ready`. If the new version does not come up, it offers a rollback
  immediately.

## Requirements

- Locally: bash, docker, java, mvn, jq, curl, unzip, rsync, git
- On the server: systemd, PostgreSQL client tools, and Keycloak installed in
  versioned directories (`/opt/keycloak-26.8.2`) with a symlink (`/opt/keycloak`)
  that the systemd unit starts from
- PostgreSQL as Keycloak's database
- Providers as Maven projects with `<keycloak.version>` in `pom.xml`

Developed and used with Keycloak 26.x on Linux.

## Getting started

Keep your configuration in a repository of your own, with this one as a git
submodule. Your `release.env` and `conf/keycloak.conf` are committed there, so
the git history of `release.env` becomes your deploy log, and every release
commit also records which version of these scripts tested and deployed it.

```sh
mkdir my-keycloak-deploy && cd my-keycloak-deploy && git init
git submodule add https://github.com/jnylin/keycloak-upgrade-pipeline pipeline
git -C pipeline checkout v1.0.0 && git add pipeline     # pin a tag
cp pipeline/release.env.example release.env      # your Keycloak version, providers, themes
cp pipeline/deploy.conf.example deploy.conf      # local paths, GIT_BASE, SSH target (not committed)
mkdir conf && cp /path/to/keycloak.conf conf/    # your production config, without secrets
printf '%s\n' deploy.conf '*.local.conf' dist/ work/ .tested '*.dump' >.gitignore
```

Then run the scripts from that directory: `pipeline/test.sh`,
`pipeline/deploy.sh` and so on. They look for `release.env`, `deploy.conf`,
`conf/` and keep their state (`dist/`, `work/`, `.tested`) in:

1. `KC_PIPELINE_DIR`, if set
2. otherwise the current directory, if it has a `release.env`
3. otherwise the directory the scripts are in (so a plain fork or copy of this
   repository also works)

Upgrading the scripts is a deliberate step, like bumping a provider:
`git -C pipeline checkout v1.1.0`, commit, and run `test.sh` again.
`deploy.sh` refuses to deploy with scripts other than the ones that ran the
test.

## Usage

Run from your config directory (see above); with the submodule layout, `./`
below is `pipeline/`.

```sh
./build.sh                                   # build only
./check.sh --kc-home /opt/keycloak-26.8.2    # check an installation (static)
./test.sh --compare /opt/keycloak-26.6.3     # the full test
./test.sh --keep                             # keep the test instance running for manual testing
./test.sh --stop
./deploy.sh --dry-run                        # what would change on the server?
./deploy.sh
sudo ./cutover.sh --dry-run /opt/keycloak-26.8.2   # on the server: checks before the switch
sudo ./cutover.sh /opt/keycloak-26.8.2             # on the server: the switch
sudo ./cutover.sh --rollback                       # on the server: back again
```

Every script has `--help`.

## Upgrade procedure

1. **New Keycloak:** unpack it as `/opt/keycloak-X.Y.Z` locally and set `KC_DIST`.
   Read the [upgrading guide](https://www.keycloak.org/docs/latest/upgrading/)
   and diff the new `conf/keycloak.conf` against yours.
2. **Providers:** in each provider repository, bump `keycloak.version` in
   `pom.xml`, run `mvn package`, commit, tag and push.
3. **release.env:** update `KEYCLOAK_VERSION` and the refs.
4. **Production dump:** see [below](#production-dump).
5. **Test:** `./test.sh --compare /opt/keycloak-<old>` must pass. Read the WARN
   lines in the report.
6. **By hand:** `./test.sh --keep`, log in to the admin console and look at your
   themes, clients, identity providers and user federation. Finish with
   `./test.sh --stop`.
7. **Commit** `release.env`, e.g. `Release: Keycloak 26.8.2 + my-mapper 1.2.0`.
8. **Prepare the new directory on the server** (production keeps running from
   `/opt/keycloak`):
   ```sh
   cd /opt && sudo tar xzf keycloak-X.Y.Z.tar.gz        # verify the checksum first
   sudo cp -a /opt/keycloak/conf/. /opt/keycloak-X.Y.Z/conf/   # + changes from step 1
   ```
   Set `SSH_HOST` and `KC_HOME_PROD=/opt/keycloak-X.Y.Z` (the new directory,
   not the symlink) in `deploy.conf`, run `./deploy.sh --dry-run`, then
   `./deploy.sh`. `REMOTE_SUDO=sudo` requires passwordless sudo. Otherwise let
   your account own the directory while preparing it, then run
   `sudo chown -R --reference=/opt/keycloak-<old> /opt/keycloak-X.Y.Z`.
9. **The cutover**, on the server in `tmux` (or `screen`):
   ```sh
   scp cutover.sh <server>:                          # from your machine
   sudo ./cutover.sh --dry-run /opt/keycloak-X.Y.Z   # checks only, no tmux needed
   tmux                                              # or: tmux attach
   sudo ./cutover.sh /opt/keycloak-X.Y.Z
   ```
   **Why tmux:** between stop and start production is down, and the start
   (= the migration) can take up to `START_TIMEOUT` (10 min). If the SSH
   connection drops (VPN, wifi, a laptop going to sleep), the terminal is gone.
   The script ignores SIGHUP, but the output is lost, and the question "Roll back
   to ... now?" cannot be answered and counts as no. Keycloak could then be down
   without you seeing why. In tmux the script keeps running on the server: log in
   again and run `tmux attach` (`screen -r`) to get the output and the question
   back. The same goes for `--rollback`.
10. **Back again:** `sudo ./cutover.sh --rollback`. The migrated database is
    renamed to `keycloak_failed_<time>` (kept), the backup is restored, the
    symlink points back and the old version starts. Backup and state live in
    `/var/backups/keycloak/`.

`cutover.sh` reads `KC_LINK`, `KC_SERVICE`, `KC_DB`, `BACKUP_DIR`,
`START_TIMEOUT` and `HEALTH_URL` from the environment; see `--help`.

## Production dump

The test needs a copy of the production database. **The unsanitized dump must
never leave the server**: it contains user data, realm keys and secrets.
Sanitize a copy on the server with `sanitize.sql` (production is only read,
Keycloak does not need to be stopped):

```sh
umask 077
sudo -u keycloak pg_dump -Fc -d keycloak > /tmp/kc.dump
sudo -u postgres createdb kc_sanitize
sudo -u postgres pg_restore -d kc_sanitize --no-owner --no-acl < /tmp/kc.dump
shred -u /tmp/kc.dump
sudo -u postgres psql -d kc_sanitize -v ON_ERROR_STOP=1 < sanitize.sql
sudo -u postgres pg_dump -Fc -d kc_sanitize > ~/keycloak-sanitized.dump
sudo -u postgres dropdb kc_sanitize
```

`sanitize.sql` deletes all users except service accounts (with credentials,
attributes, sessions, consents and events), deletes realm keys and cluster
certificates, replaces client, identity provider, SMTP, authenticator and LDAP
secrets, and points LDAP and SMTP to unreachable addresses. It runs in a
single transaction and refuses to run in a database called `keycloak`.

> [!WARNING]
> `sanitize.sql` is written for the Keycloak versions and setups it has been
> used with. Your providers, or a newer Keycloak schema, may store secrets in
> places it does not know about. **Read the report it prints.** Anything listed
> under "Settings that SOUND secret and were not replaced" must be reviewed, and
> added to the script if needed, before the dump leaves the server. You are
> responsible for what you copy off the server.

Then fetch `keycloak-sanitized.dump` with `scp`, store it outside the
repository and delete it on the server.

## Good to know

- The test instance runs with `KC_CACHE=local` and empties `JGROUPS_PING` so
  it does not try to join the production cluster nodes found in the dump. It
  listens on 127.0.0.1 only.
- Realm keys are deleted from the dump; Keycloak generates new ones in the
  test instance. Tokens and SAML signatures from it are not valid anywhere else.
- If the admin console in `master` is bound to a passkey flow, `test.sh --keep`
  removes that binding in the test database, because passkeys do not work on
  `localhost`.
- `deploy.sh` never touches the installation that is running. It deploys into
  a new directory and `cutover.sh` makes the switch.

## Status

This is shared as-is, in the hope that it is useful. It is used in production
for one Keycloak installation, but it has not been tested against every setup.
Read the scripts before you run them, and run `--dry-run` first. Issues and
pull requests are welcome, but there is no promise of support.

## License

[MIT](LICENSE)
