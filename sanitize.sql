-- Sanitizes a COPY of the Keycloak database before it may leave the server.
-- NEVER run against the production database. See README, "Production dump".
--
--   sudo -u postgres psql -d kc_sanitize -v ON_ERROR_STOP=1 < sanitize.sql
--
-- Removes: users (except service accounts) and everything attached to them,
-- sessions, events, realm keys, JGroups certificates.
-- Replaces: client, IdP, SMTP and LDAP secrets, pairwise keys.
-- Points LDAP and SMTP to addresses that cannot be reached.
-- Everything runs in one transaction: if anything fails, nothing changes.
--
-- Written for and tested against specific Keycloak versions and setups. Your
-- providers may store secrets elsewhere. ALWAYS read the report at the end.

\set ON_ERROR_STOP on
BEGIN;

-- Safety catch: refuse to run in a database called keycloak.
DO $$ BEGIN
    IF current_database() = 'keycloak' THEN
        RAISE EXCEPTION 'The database is called keycloak - run sanitize.sql only against a copy (e.g. kc_sanitize)';
    END IF;
END $$;

-- Find the schema Keycloak lives in (usually public).
SELECT set_config('search_path',
    (SELECT schemaname FROM pg_stat_user_tables WHERE relname = 'user_entity' LIMIT 1), false);

-- ---- 1. Users ----------------------------------------------------------------
CREATE TEMP TABLE doomed AS
    SELECT id FROM user_entity WHERE service_account_client_link IS NULL;

DELETE FROM user_consent_client_scope
    WHERE user_consent_id IN (SELECT id FROM user_consent WHERE user_id IN (SELECT id FROM doomed));

-- Every table with a foreign key to user_entity (credential, user_attribute,
-- federated_identity, user_role_mapping, ...). If a table is missed, the DELETE
-- on user_entity below fails and the whole transaction is rolled back.
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT c.conrelid::regclass AS tbl, a.attname AS col
        FROM pg_constraint c
        JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
        WHERE c.contype = 'f' AND c.confrelid = 'user_entity'::regclass
          AND array_length(c.conkey, 1) = 1
    LOOP
        EXECUTE format('DELETE FROM %s WHERE %I IN (SELECT id FROM doomed)', r.tbl, r.col);
    END LOOP;
END $$;

DELETE FROM user_entity WHERE id IN (SELECT id FROM doomed);

-- Sessions, events and other user-related data (only the tables that exist).
DO $$
DECLARE t text; tabs text[] := '{}';
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'event_entity', 'admin_event_entity',
        'offline_user_session', 'offline_client_session',
        'jgroups_ping', 'workflow_state', 'revoked_token', 'broker_link',
        'fed_user_attribute', 'fed_user_consent', 'fed_user_consent_cl_scope',
        'fed_user_credential', 'fed_user_group_membership',
        'fed_user_required_action', 'fed_user_role_mapping']
    LOOP
        IF to_regclass(t) IS NOT NULL THEN tabs := tabs || quote_ident(t); END IF;
    END LOOP;
    EXECUTE 'TRUNCATE ' || array_to_string(tabs, ', ');
END $$;

-- ---- 2. Keys and certificates -------------------------------------------------
-- Realm keys (RSA, HMAC, AES, ...). Keycloak creates fallback keys when needed.
DELETE FROM component_config WHERE component_id IN
    (SELECT id FROM component WHERE provider_type = 'org.keycloak.keys.KeyProvider');
DELETE FROM component WHERE provider_type = 'org.keycloak.keys.KeyProvider';

-- The cluster's JGroups certificate (with private key).
DELETE FROM server_config WHERE server_config_key LIKE 'crt\_%';

-- Client-specific SAML keys and rotated client secrets.
DELETE FROM client_attributes
    WHERE name ILIKE '%private.key%' OR name LIKE 'client.secret.rotated%';

-- ---- 3. Secrets ----------------------------------------------------------------
UPDATE client SET secret = 'SANITIZED' WHERE secret IS NOT NULL AND secret <> '';

-- Pairwise keys must be valid hex for the mappers to work in the test.
UPDATE protocol_mapper_config
    SET value = md5(random()::text) || md5(random()::text)
    WHERE name = 'pairwise.secret' AND value <> '';
UPDATE client_attributes
    SET value = md5(random()::text) || md5(random()::text)
    WHERE name = 'pairwise.secret' AND value <> '';
UPDATE protocol_mapper_config
    SET value = md5(random()::text)
    WHERE name = 'pairwiseSubAlgorithmSalt' AND value <> '';

UPDATE identity_provider_config SET value = 'SANITIZED'
    WHERE name IN ('clientSecret', 'clientAssertionSigningKey') AND value <> '';

UPDATE realm_smtp_config SET value = 'SANITIZED' WHERE name = 'password';
UPDATE realm_smtp_config SET value = 'smtp.invalid' WHERE name = 'host';

UPDATE authenticator_config_entry SET value = 'SANITIZED'
    WHERE name IN ('secret', 'secretKey', 'apiKey') AND value <> '';

-- LDAP: invalid address, no periodic sync, no bind password.
UPDATE component_config SET value = 'SANITIZED'
    WHERE name IN ('bindCredential', 'secret', 'password', 'clientSecret',
                   'keystorePassword', 'keyPassword', 'truststorePassword');
UPDATE component_config SET value = 'ldap://127.0.0.1:1'
    WHERE name = 'connectionUrl'
      AND component_id IN (SELECT id FROM component WHERE provider_id = 'ldap');
UPDATE component_config SET value = '-1'
    WHERE name IN ('fullSyncPeriod', 'changedSyncPeriod')
      AND component_id IN (SELECT id FROM component WHERE provider_id = 'ldap');

-- ---- 4. Report -----------------------------------------------------------------
\echo
\echo '== Left after sanitizing (should be 0 except service accounts)'
SELECT 'user_entity' AS tbl, count(*) FROM user_entity
UNION ALL SELECT 'of which not service accounts', count(*) FROM user_entity WHERE service_account_client_link IS NULL
UNION ALL SELECT 'credential', count(*) FROM credential
UNION ALL SELECT 'user_attribute', count(*) FROM user_attribute
UNION ALL SELECT 'federated_identity', count(*) FROM federated_identity
UNION ALL SELECT 'event_entity', count(*) FROM event_entity
UNION ALL SELECT 'key components', count(*) FROM component WHERE provider_type = 'org.keycloak.keys.KeyProvider';

\echo '== Settings that SOUND secret and were not replaced. Review the names (values are not shown).'
WITH cfg(tbl, name, value) AS (
              SELECT 'client_attributes', name, value FROM client_attributes
    UNION ALL SELECT 'protocol_mapper_config', name, value FROM protocol_mapper_config
    UNION ALL SELECT 'component_config', name, value FROM component_config
    UNION ALL SELECT 'identity_provider_config', name, value FROM identity_provider_config
    UNION ALL SELECT 'idp_mapper_config', name, value FROM idp_mapper_config
    UNION ALL SELECT 'authenticator_config_entry', name, value FROM authenticator_config_entry
    UNION ALL SELECT 'realm_attribute', name, value FROM realm_attribute
    UNION ALL SELECT 'realm_smtp_config', name, value FROM realm_smtp_config
    UNION ALL SELECT 'server_config', server_config_key, value FROM server_config
)
SELECT tbl, name, count(*) AS row_count
FROM cfg
WHERE name ~* '(secret|password|private|credential|salt|apikey|api\.key|crt_)'
  AND name !~* '(time|policy|enabled|type)$'
  AND name NOT LIKE 'webAuthnPolicy%'
  AND name NOT IN ('pairwise.secret', 'pairwiseSubAlgorithmSalt', 'credentials',
                   'require.password.update.after.registration',
                   'client_credentials.use_refresh_token',
                   'useKerberosForPasswordAuthentication', 'usePasswordModifyExtendedOp')
  AND coalesce(value, '') NOT IN ('', 'SANITIZED')
GROUP BY tbl, name ORDER BY tbl, name;

\echo '== server_config keys that remain'
SELECT server_config_key FROM server_config ORDER BY 1;

COMMIT;
