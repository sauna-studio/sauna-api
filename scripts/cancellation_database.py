"""Disposable, role-separated application and cancellation clients on loopback."""
import hashlib
import os
import secrets

import worker_database

INPUTS = ('db/confirmation/002_allocations.sql', 'db/cancellation/001_grants.sql',
          'db/cancellation/001_access.sql', 'db/cancellation/002_allocations.sql', 'db/cancellation/002_accept.sql',
          'db/cancellation/003_release_grants.sql', 'db/cancellation/003_release.sql',
          'db/cancellation/004_dispatch_grants.sql',
          'db/cancellation/004_dispatch.sql', 'db/cancellation/005_receipt.sql',
          'db/cancellation/006_reservations.sql', 'db/cancellation/007_facility.sql',
          'db/cancellation/008_facility_refunds.sql',
          'scripts/fixtures/cancellation_requests.sql', 'scripts/fixtures/reservation_history.sql')

BOOTSTRAP = r'''set -eu
umask 077
test "$1" = 0.0.0.0 && test "$2" = cancellation || exit 1
run_dir=$(mktemp -d /tmp/sauna-cancellation.XXXXXXXX)
cp -R /input/. "$run_dir/"
for source in customer-password cancellation-password dispatch-password release-password delivery-password session-digests; do
    cp "/approved/$source" "$run_dir/"
    chmod 600 "$run_dir/$source"
done
chown -R postgres:postgres "$run_dir"
exec gosu postgres env -i PATH=/usr/lib/postgresql/18/bin:/usr/local/bin:/usr/bin:/bin HOME="$run_dir" LANG=C.UTF-8 /bin/bash "$run_dir/start.sh" "$run_dir" "$1" "$3"
'''

START = r'''set -euo pipefail
umask 077
run_dir=$1
listen=$2
owner=$3
[[ $(id -un) == postgres && $run_dir =~ ^/tmp/sauna-cancellation\.[A-Za-z0-9]+$ && $HOME == "$run_dir" ]]
[[ $listen == 0.0.0.0 && $owner =~ ^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$ ]]
[[ $(postgres --version) == 'postgres (PostgreSQL) 18.'* ]]
database=sauna_cancellation_worker_test
cluster="$run_dir/cluster"
socket="$run_dir/socket"
mkdir -m 700 "$socket"
initdb --pgdata="$cluster" --auth-local=peer --auth-host=reject > "$run_dir/init.log" 2>&1
cat > "$cluster/pg_ident.conf" <<'CONF'
sauna_ci postgres sauna_admin
sauna_ci postgres sauna_app
sauna_ci postgres sauna_cancel_install
sauna_ci postgres sauna_cancel_east
sauna_ci postgres sauna_dispatch_install
sauna_ci postgres sauna_dispatch_east
sauna_ci postgres sauna_release_install
sauna_ci postgres sauna_release_east
sauna_ci postgres sauna_delivery_test
CONF
cat > "$cluster/pg_hba.conf" <<'CONF'
local all postgres peer
local sauna_cancellation_worker_test sauna_admin,sauna_app,sauna_cancel_install,sauna_cancel_east,sauna_dispatch_install,sauna_dispatch_east peer map=sauna_ci
local sauna_cancellation_worker_test sauna_release_install,sauna_release_east,sauna_delivery_test peer map=sauna_ci
local all all reject
host all all 0.0.0.0/0 reject
host all all ::0/0 reject
CONF
start_cluster() {
    pg_ctl --pgdata="$cluster" --log="$run_dir/server.log" --wait start \
        --options="-c listen_addresses='$1' -c unix_socket_directories='$socket' -c unix_socket_permissions=0700 -c password_encryption=scram-sha-256 -c log_statement=none -c log_min_error_statement=panic -c log_error_verbosity=terse -c track_functions=pl -c sauna.disposable_cancellation=on -c sauna.cancellation_run='$owner'" > /dev/null
}
query() {
    psql --no-password --no-psqlrc --host="$socket" --username="$1" --dbname="$2" \
        --set=ON_ERROR_STOP=1 --tuples-only --no-align "${@:3}"
}
start_cluster ''
trap 'pg_ctl --pgdata="$cluster" --mode=immediate --wait stop > /dev/null 2>&1 || true' EXIT
[[ $(query postgres postgres -c 'SHOW data_directory') == "$cluster" ]]
[[ $(query postgres postgres -c 'SHOW listen_addresses') == '' ]]
query postgres postgres <<'SQL' > "$run_dir/setup.log" 2>&1
CREATE ROLE sauna_admin LOGIN NOINHERIT;
CREATE ROLE sauna_app LOGIN NOINHERIT;
CREATE ROLE sauna_delivery_test LOGIN NOINHERIT;
CREATE ROLE sauna_cancellation_owner NOLOGIN NOINHERIT;
CREATE ROLE sauna_cancel_install LOGIN NOINHERIT;
GRANT sauna_cancellation_owner TO sauna_cancel_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
CREATE ROLE sauna_cancel_east LOGIN NOINHERIT;
CREATE ROLE sauna_release_owner NOLOGIN NOINHERIT;
CREATE ROLE sauna_release_install LOGIN NOINHERIT;
GRANT sauna_release_owner TO sauna_release_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
CREATE ROLE sauna_release_east LOGIN NOINHERIT;
CREATE ROLE sauna_dispatch_owner NOLOGIN NOINHERIT;
CREATE ROLE sauna_dispatch_install LOGIN NOINHERIT;
GRANT sauna_dispatch_owner TO sauna_dispatch_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
CREATE ROLE sauna_dispatch_east LOGIN NOINHERIT;
CREATE DATABASE sauna_cancellation_worker_test OWNER sauna_admin;
SQL
query postgres "$database" -c "SET statement_timeout='10s';
    $(cat "$run_dir/prerequisites-bootstrap.sql")" > "$run_dir/prerequisites.log" 2>&1
verify_sql=$(cat "$run_dir/prerequisites-verify.sql")
[[ $(query sauna_admin "$database" -c "$verify_sql") == 1 ]]

# Neither the schema nor the fixture or function bodies run as postgres.
query sauna_admin "$database" -c "BEGIN; SET LOCAL statement_timeout='10s';
    $(cat "$run_dir/schema.sql")
    REVOKE CREATE ON SCHEMA public FROM PUBLIC;
    CREATE SCHEMA checkout_confirmation;
    CREATE SCHEMA customer_cancellation;
    CREATE SCHEMA cancellation_release;
    CREATE SCHEMA cancellation_refund;
    REVOKE ALL ON SCHEMA checkout_confirmation,customer_cancellation,cancellation_release,cancellation_refund FROM PUBLIC;
    $(cat "$run_dir/db/confirmation/002_allocations.sql")
    GRANT EXECUTE ON FUNCTION checkout_confirmation.allocations_match(uuid,uuid,uuid,uuid,bigint)
        TO sauna_cancellation_owner,sauna_dispatch_owner,sauna_release_owner;
    GRANT CREATE ON SCHEMA customer_cancellation TO sauna_cancellation_owner;
    GRANT USAGE ON SCHEMA customer_cancellation TO sauna_cancel_east;
    GRANT CREATE ON SCHEMA cancellation_refund TO sauna_dispatch_owner;
    GRANT USAGE ON SCHEMA cancellation_refund TO sauna_dispatch_east;
    GRANT CREATE ON SCHEMA cancellation_release TO sauna_release_owner;
    GRANT USAGE ON SCHEMA cancellation_release TO sauna_release_east;
    $(cat "$run_dir/db/cancellation/001_grants.sql")
    $(cat "$run_dir/db/cancellation/003_release_grants.sql")
    $(cat "$run_dir/db/cancellation/004_dispatch_grants.sql")
    $(cat "$run_dir/scripts/fixtures/cancellation_requests.sql")
    $(cat "$run_dir/scripts/fixtures/reservation_history.sql")
    INSERT INTO public.facility_memberships(facility_id,user_id,role)
        VALUES ('02000000-0000-4000-8000-000000000001','02000002-0000-4000-8000-000000000021','manager'),
               ('02000000-0000-4000-8000-000000000001','02000002-0000-4000-8000-000000000013','owner'),
               ('02000000-0000-4000-8000-000000000001','02000002-0000-4000-8000-000000000005','staff'),
               ('02000000-0000-4000-8000-000000000002','02000002-0000-4000-8000-000000000018','manager');
    INSERT INTO public.cancellation_refund_roles(role_oid,role_name,facility_id,enabled)
        SELECT oid,rolname,'02000000-0000-4000-8000-000000000001',true FROM pg_roles WHERE rolname='sauna_dispatch_east';
    INSERT INTO public.cancellation_release_roles(role_oid,role_name,facility_id,enabled)
        SELECT oid,rolname,'02000000-0000-4000-8000-000000000001',true FROM pg_roles WHERE rolname='sauna_release_east';
    COMMIT;" > "$run_dir/schema.log" 2>&1
query sauna_cancel_install "$database" -c "BEGIN; SET LOCAL ROLE sauna_cancellation_owner;
    $(cat "$run_dir/db/cancellation/001_access.sql")
    $(cat "$run_dir/db/cancellation/002_allocations.sql")
    $(cat "$run_dir/db/cancellation/002_accept.sql")
    $(cat "$run_dir/db/cancellation/006_reservations.sql")
    $(cat "$run_dir/db/cancellation/007_facility.sql")
    $(cat "$run_dir/db/cancellation/008_facility_refunds.sql")
    GRANT EXECUTE ON FUNCTION customer_cancellation.lock_booking(uuid,uuid,uuid),
        customer_cancellation.payment_clear(uuid,uuid,text,boolean),
        customer_cancellation.booking_basis(uuid,uuid,uuid,boolean),
        customer_cancellation.current_claims(uuid,uuid,uuid,uuid),
        customer_cancellation.claims_match(uuid,uuid,uuid,uuid) TO sauna_dispatch_owner,sauna_release_owner;
    GRANT EXECUTE ON FUNCTION customer_cancellation.preview(uuid,uuid,uuid,bytea),
        customer_cancellation.accept(uuid,uuid,uuid,uuid,bytea,text,bigint,bigint),
        customer_cancellation.outcome(uuid,uuid,uuid,uuid,bytea),
        customer_cancellation.reservations(uuid,uuid,bytea,uuid,uuid,integer),
        customer_cancellation.facility_preview(uuid,uuid,uuid,bytea),
        customer_cancellation.facility_accept(uuid,uuid,uuid,uuid,bytea,text,text,bigint),
        customer_cancellation.facility_outcome(uuid,uuid,uuid,uuid,bytea),
        customer_cancellation.facility_refunds(uuid,uuid,bytea,boolean,timestamptz,uuid,integer),
        customer_cancellation.facility_resolve_refund(uuid,uuid,uuid,bytea,integer,text[],text),
        customer_cancellation.facility_release_seats(uuid,uuid,uuid,bytea,integer) TO sauna_cancel_east;
    COMMIT;" > "$run_dir/install.log" 2>&1
query sauna_dispatch_install "$database" -c "BEGIN; SET LOCAL ROLE sauna_dispatch_owner;
    $(cat "$run_dir/db/cancellation/004_dispatch.sql")
    $(cat "$run_dir/db/cancellation/005_receipt.sql")
    GRANT EXECUTE ON FUNCTION cancellation_refund.prepare(uuid,uuid,uuid),
        cancellation_refund.authorize_once(uuid,uuid,uuid,uuid,bigint,uuid,text,text,text,bigint,bigint,bigint,bigint,bytea),
        cancellation_refund.stop(uuid,uuid,uuid,uuid,text,text),
        cancellation_refund.receipt(uuid,uuid,uuid,uuid),
        cancellation_refund.record_verified(uuid,uuid,uuid,uuid,text,bytea,text,bigint,text,text),
        cancellation_refund.pending(uuid,uuid,integer),
        cancellation_refund.due_checks(uuid,uuid,integer),
        cancellation_refund.record_check(uuid,uuid,uuid,uuid)
        TO sauna_dispatch_east;
    COMMIT;" > "$run_dir/dispatch.log" 2>&1
query sauna_release_install "$database" -c "BEGIN; SET LOCAL ROLE sauna_release_owner;
    $(cat "$run_dir/db/cancellation/003_release.sql")
    GRANT EXECUTE ON FUNCTION cancellation_release.complete_without_refund(uuid,uuid,uuid),
        cancellation_release.outcome(uuid,uuid,uuid),
        cancellation_release.complete_after_refund(uuid,uuid,uuid),
        cancellation_release.refunded_outcome(uuid,uuid,uuid),
        cancellation_release.complete_by_decision(uuid,uuid,uuid),
        cancellation_release.decided_outcome(uuid,uuid,uuid),
        cancellation_release.pending(uuid,uuid,integer) TO sauna_release_east;
    COMMIT;" > "$run_dir/release.log" 2>&1
cd "$run_dir"
query sauna_admin "$database" <<'SQL' > /dev/null 2>&1
BEGIN;
REVOKE CREATE ON SCHEMA customer_cancellation FROM sauna_cancellation_owner;
REVOKE CREATE ON SCHEMA cancellation_refund FROM sauna_dispatch_owner;
REVOKE CREATE ON SCHEMA cancellation_release FROM sauna_release_owner;
GRANT SELECT (user_id,credential_id,token_hash,origin,created_at,expires_at,revoked_at), UPDATE (revoked_at)
    ON public.auth_sessions TO sauna_app;
GRANT SELECT (id,user_id,revoked_at), UPDATE (revoked_at) ON public.passkey_credentials TO sauna_app;
GRANT SELECT (facility_id,id,user_id,status) ON public.reservations TO sauna_app;
GRANT SELECT (id) ON public.facilities TO sauna_app;
GRANT SELECT (facility_id,user_id,role,status) ON public.facility_memberships TO sauna_app;
-- The existing receiver locks these four rows even for an exact redelivery.
-- This fixture only exercises confirmed bookings, never a payment transition.
GRANT SELECT (id), UPDATE (id) ON public.facilities TO sauna_delivery_test;
GRANT SELECT (facility_id,reservation_id,hold_id,user_id,payment_status)
    ON public.reservation_holds TO sauna_delivery_test;
GRANT SELECT (facility_id,id,user_id,state,expires_at,quote_id), UPDATE (id)
    ON public.inventory_holds TO sauna_delivery_test;
GRANT SELECT (facility_id,id,user_id,currency,total_minor) ON public.cart_quotes TO sauna_delivery_test;
GRANT SELECT (facility_id,id,user_id,status,currency,total_minor), UPDATE (id)
    ON public.reservations TO sauna_delivery_test;
GRANT SELECT (facility_id,reservation_id,user_id,create_key,refund_key,currency,total_minor,created_at,expires_at,
              state,session_id,payment_id,paid_at,refund_id,refund_started_at), UPDATE (reservation_id)
    ON public.checkout_attempts TO sauna_delivery_test;
GRANT SELECT (facility_id,reservation_id) ON public.checkout_completion_observations TO sauna_delivery_test;
GRANT SELECT (facility_id,reservation_id,kind,charge_digest) ON public.checkout_refund_evidence TO sauna_delivery_test;
GRANT SELECT (event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id,recovered),
    INSERT (event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
    ON public.checkout_event_receipts TO sauna_delivery_test;
CREATE TEMP TABLE fixture_sessions (
    user_id uuid, origin text, digest text NOT NULL UNIQUE CHECK (digest ~ '^[0-9a-f]{64}$'),
    PRIMARY KEY (user_id,origin)
) ON COMMIT DROP;
\copy fixture_sessions FROM 'session-digests'
DO $body$
BEGIN
    UPDATE public.auth_sessions s SET token_hash=decode(f.digest,'hex')
        FROM fixture_sessions f WHERE f.user_id=s.user_id AND f.origin=s.origin;
    IF (SELECT count(*) FROM fixture_sessions)<>60 OR EXISTS (
        SELECT FROM fixture_sessions f FULL JOIN
            (SELECT user_id,origin,token_hash FROM public.auth_sessions) s
            ON s.user_id=f.user_id AND s.origin=f.origin AND s.token_hash=decode(f.digest,'hex')
        WHERE f.user_id IS NULL OR s.user_id IS NULL
    ) THEN RAISE EXCEPTION 'Incomplete synthetic sessions'; END IF;
END;
$body$;
UPDATE public.auth_sessions SET expires_at=clock_timestamp()-interval '1 second'
WHERE user_id='02000002-0000-4000-8000-000000000009';
UPDATE public.passkey_credentials SET revoked_at=clock_timestamp()
WHERE user_id='02000002-0000-4000-8000-000000000010';
COMMIT;
SQL
query postgres postgres <<'SQL' >> "$run_dir/setup.log" 2>&1
REVOKE sauna_cancellation_owner FROM sauna_cancel_install;
ALTER ROLE sauna_cancel_install NOLOGIN;
REVOKE sauna_dispatch_owner FROM sauna_dispatch_install;
ALTER ROLE sauna_dispatch_install NOLOGIN;
REVOKE sauna_release_owner FROM sauna_release_install;
ALTER ROLE sauna_release_install NOLOGIN;
SQL
[[ $(query sauna_admin "$database" -c "$verify_sql") == 1 ]]
[[ $(query sauna_admin "$database" -c "SELECT count(*)=1 AND bool_and(
    role_oid='sauna_cancel_east'::regrole::oid::bigint AND role_name='sauna_cancel_east'
    AND facility_id='02000000-0000-4000-8000-000000000001' AND enabled)
    AND NOT has_any_column_privilege('sauna_cancellation_owner','public.cancellation_refund_targets','SELECT,INSERT,UPDATE')
    AND NOT has_any_column_privilege('sauna_cancellation_owner','public.refund_bindings','SELECT,INSERT,UPDATE')
    AND NOT EXISTS (
        SELECT FROM pg_attribute a JOIN pg_class t ON t.oid=a.attrelid
        WHERE t.relnamespace='public'::regnamespace AND a.attnum>0 AND NOT a.attisdropped
          AND t.relname IN ('cancellation_refund_dispatches','cancellation_refund_results','cancellation_refund_stops')
          AND (has_column_privilege('sauna_cancellation_owner',t.oid,a.attnum,'INSERT,UPDATE,REFERENCES')
            OR has_column_privilege('sauna_cancellation_owner',t.oid,a.attnum,'SELECT')<>(
                a.attname IN ('facility_id','reservation_id') OR CASE t.relname
                    WHEN 'cancellation_refund_dispatches' THEN a.attname IN ('request_id','authorized_at')
                    WHEN 'cancellation_refund_results' THEN a.attname IN ('request_id','result','resolved_at')
                    ELSE a.attname='reason' END)))
    AND NOT EXISTS (SELECT FROM public.reservation_cancellations)
    AND NOT EXISTS (SELECT FROM public.cancellation_claim_snapshots)
    AND NOT EXISTS (SELECT FROM public.cancellation_refund_starts)
    AND NOT EXISTS (SELECT FROM public.cancellation_refund_targets)
    AND NOT EXISTS (SELECT FROM public.cancellation_refund_dispatches)
    AND NOT EXISTS (SELECT FROM public.cancellation_refund_stops)
    AND NOT EXISTS (SELECT FROM public.cancellation_refund_resolutions)
    AND NOT EXISTS (SELECT FROM public.cancellation_release_decisions)
    AND NOT EXISTS (SELECT FROM public.cancellation_decided_releases)
    AND NOT EXISTS (SELECT FROM public.cancellation_refund_checks)
    AND NOT EXISTS (SELECT FROM public.refund_bindings)
    AND NOT EXISTS (SELECT FROM public.cancellation_refund_results)
    AND NOT EXISTS (SELECT FROM public.cancellation_inventory_releases)
    FROM public.cancellation_request_roles") == t ]]
[[ $(query sauna_admin "$database" -c "SELECT count(*)=1 AND bool_and(
    role_oid='sauna_dispatch_east'::regrole::oid::bigint AND role_name='sauna_dispatch_east'
    AND facility_id='02000000-0000-4000-8000-000000000001' AND enabled)
    AND NOT has_column_privilege('sauna_dispatch_owner','public.inventory_claims','released_at','UPDATE')
    AND NOT has_any_column_privilege('sauna_dispatch_owner','public.cancellation_inventory_releases','INSERT,UPDATE')
    FROM public.cancellation_refund_roles") == t ]]
[[ $(query sauna_admin "$database" -c "SELECT count(*)=1 AND bool_and(
    role_oid='sauna_release_east'::regrole::oid::bigint AND role_name='sauna_release_east'
    AND facility_id='02000000-0000-4000-8000-000000000001' AND enabled)
    AND NOT has_any_column_privilege('sauna_release_owner','public.refund_bindings','INSERT,UPDATE')
    AND NOT has_any_column_privilege('sauna_release_owner','public.cancellation_refund_dispatches','INSERT,UPDATE')
    AND NOT has_column_privilege('sauna_release_owner','public.cancellation_refund_dispatches','charge_digest','SELECT')
    AND NOT EXISTS (SELECT FROM unnest(ARRAY['refund_key','started_at','refund_id']) AS field(name)
        WHERE has_column_privilege('sauna_release_owner','public.cancellation_refund_results',field.name,'INSERT,UPDATE'))
    FROM public.cancellation_release_roles") == t ]]
[[ $(query sauna_admin "$database" -c "SELECT count(*) FROM pg_roles r
    WHERE rolname IN ('sauna_cancel_east','sauna_app','sauna_cancellation_owner','sauna_cancel_install',
                      'sauna_dispatch_east','sauna_dispatch_owner','sauna_dispatch_install',
                      'sauna_release_east','sauna_release_owner','sauna_release_install','sauna_delivery_test')
      AND rolcanlogin=(rolname IN ('sauna_app','sauna_cancel_east','sauna_dispatch_east','sauna_release_east','sauna_delivery_test'))
      AND NOT (rolsuper OR rolinherit OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
      AND NOT has_schema_privilege(oid,'public','CREATE')
      AND NOT has_schema_privilege(oid,'customer_cancellation','CREATE')
      AND NOT has_schema_privilege(oid,'cancellation_refund','CREATE')
      AND NOT has_schema_privilege(oid,'cancellation_release','CREATE')
      AND NOT has_schema_privilege(oid,'checkout_confirmation','CREATE')
      AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.member=r.oid OR m.roleid=r.oid)") == 11 ]]
[[ $(query sauna_admin "$database" -c "SELECT count(*)=1 AND bool_and(
    p.oid='checkout_confirmation.allocations_match(uuid,uuid,uuid,uuid,bigint)'::regprocedure
    AND NOT p.prosecdef AND p.proowner='sauna_admin'::regrole
    AND p.proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
    AND ARRAY(SELECT grantee FROM aclexplode(p.proacl) ORDER BY grantee)
        =ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
            ('sauna_admin','sauna_cancellation_owner','sauna_dispatch_owner','sauna_release_owner') ORDER BY oid))
    FROM pg_proc p WHERE pronamespace='checkout_confirmation'::regnamespace") == t ]]
for role in sauna_cancel_east sauna_app sauna_dispatch_east sauna_release_east sauna_delivery_test; do
    [[ $(query "$role" "$database" -c "
        WITH tables AS (
            SELECT oid,relname::text AS rel FROM pg_class
            WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f')
        ), expected AS (
            SELECT rel,priv,unnest(string_to_array(cols,' ')) AS col FROM (VALUES
                ('auth_sessions','SELECT','user_id credential_id token_hash origin created_at expires_at revoked_at'),
                ('auth_sessions','UPDATE','revoked_at'),
                ('passkey_credentials','SELECT','id user_id revoked_at'),
                ('passkey_credentials','UPDATE','revoked_at'),
                ('reservations','SELECT','facility_id id user_id status'),
                ('facilities','SELECT','id'),
                ('facility_memberships','SELECT','facility_id user_id role status')
            ) AS g(rel,priv,cols) WHERE current_user='sauna_app'
            UNION ALL
            SELECT rel,priv,unnest(string_to_array(cols,' ')) FROM (VALUES
                ('facilities','SELECT','id'),
                ('facilities','UPDATE','id'),
                ('reservation_holds','SELECT','facility_id reservation_id hold_id user_id payment_status'),
                ('inventory_holds','SELECT','facility_id id user_id state expires_at quote_id'),
                ('inventory_holds','UPDATE','id'),
                ('cart_quotes','SELECT','facility_id id user_id currency total_minor'),
                ('reservations','SELECT','facility_id id user_id status currency total_minor'),
                ('reservations','UPDATE','id'),
                ('checkout_attempts','SELECT','facility_id reservation_id user_id create_key refund_key currency ' ||
                    'total_minor created_at expires_at state session_id payment_id paid_at refund_id refund_started_at'),
                ('checkout_attempts','UPDATE','reservation_id'),
                ('checkout_completion_observations','SELECT','facility_id reservation_id'),
                ('checkout_refund_evidence','SELECT','facility_id reservation_id kind charge_digest'),
                ('checkout_event_receipts','SELECT','event_id facility_id reservation_id session_id event_type paid payment_id recovered'),
                ('checkout_event_receipts','INSERT','event_id facility_id reservation_id session_id event_type paid payment_id')
            ) AS g(rel,priv,cols) WHERE current_user='sauna_delivery_test'
        ), actual AS (
            SELECT t.rel,g.priv,a.attname::text AS col FROM tables t JOIN pg_attribute a ON a.attrelid=t.oid
            CROSS JOIN (VALUES ('SELECT'),('UPDATE'),('INSERT')) AS g(priv)
            WHERE a.attnum>0 AND NOT a.attisdropped AND has_column_privilege(t.oid,a.attnum,g.priv)
        ), functions AS (
            SELECT p.*,p.proname IN ('preview','accept','outcome','reservations',
                                        'facility_preview','facility_accept','facility_outcome','facility_refunds',
                                        'facility_resolve_refund','facility_release_seats') AS entry
            FROM pg_proc p WHERE pronamespace='customer_cancellation'::regnamespace
        ), dispatch AS (
            SELECT p.*,p.proname IN ('prepare','authorize_once','stop','receipt','record_verified','pending',
                                 'due_checks','record_check') AS entry
            FROM pg_proc p WHERE pronamespace='cancellation_refund'::regnamespace
        ), releases AS (
            SELECT p.*,p.proname IN ('complete_without_refund','outcome','complete_after_refund','refunded_outcome',
                                 'complete_by_decision','decided_outcome','pending') AS entry
            FROM pg_proc p WHERE pronamespace='cancellation_release'::regnamespace
        )
        SELECT current_user=session_user AND current_user='$role' AND inet_client_addr() IS NULL
          AND has_schema_privilege('customer_cancellation','USAGE')=(current_user='sauna_cancel_east')
          AND has_schema_privilege('cancellation_refund','USAGE')=(current_user='sauna_dispatch_east')
          AND has_schema_privilege('cancellation_release','USAGE')=(current_user='sauna_release_east')
          AND NOT has_schema_privilege('checkout_confirmation','USAGE')
          AND NOT EXISTS (SELECT FROM tables WHERE
            has_table_privilege(oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
            OR has_any_column_privilege(oid,'REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION'))
          AND NOT EXISTS (TABLE actual EXCEPT TABLE expected)
          AND NOT EXISTS (TABLE expected EXCEPT TABLE actual)
          AND (SELECT count(*)=27 AND count(*) FILTER (WHERE entry)=10
              AND bool_and(proowner='sauna_cancellation_owner'::regrole
              AND proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
              AND has_function_privilege('sauna_dispatch_owner',oid,'EXECUTE')=
                  (proname IN ('lock_booking','payment_clear','booking_basis','current_claims','claims_match'))
              AND has_function_privilege('sauna_release_owner',oid,'EXECUTE')=
                  (proname IN ('lock_booking','payment_clear','booking_basis','current_claims','claims_match'))
              AND prosecdef=entry AND has_function_privilege(oid,'EXECUTE')=(entry AND current_user='sauna_cancel_east')
              AND NOT has_function_privilege(oid,'EXECUTE WITH GRANT OPTION')) FROM functions)
          AND (SELECT count(*)=13 AND count(*) FILTER (WHERE entry)=8
              AND bool_and(proowner='sauna_dispatch_owner'::regrole
              AND proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
              AND prosecdef=entry AND has_function_privilege(oid,'EXECUTE')=(entry AND current_user='sauna_dispatch_east')
              AND NOT has_function_privilege('sauna_release_owner',oid,'EXECUTE')
              AND NOT has_function_privilege(oid,'EXECUTE WITH GRANT OPTION')) FROM dispatch)
          AND (SELECT count(*)=11 AND count(*) FILTER (WHERE entry)=7
              AND bool_and(proowner='sauna_release_owner'::regrole
              AND proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
              AND prosecdef=entry AND has_function_privilege(oid,'EXECUTE')=(entry AND current_user='sauna_release_east')
              AND NOT has_function_privilege('sauna_dispatch_owner',oid,'EXECUTE')
              AND NOT has_function_privilege(oid,'EXECUTE WITH GRANT OPTION')) FROM releases)") == t ]]
done

query postgres postgres --set=dir="$run_dir" <<'SQL' >> "$run_dir/setup.log" 2>&1
SELECT set_config('sauna.credential_directory', :'dir', false);
DO $body$
DECLARE
    customer text := pg_read_file(current_setting('sauna.credential_directory') || '/customer-password');
    worker text := pg_read_file(current_setting('sauna.credential_directory') || '/cancellation-password');
    dispatcher text := pg_read_file(current_setting('sauna.credential_directory') || '/dispatch-password');
    releaser text := pg_read_file(current_setting('sauna.credential_directory') || '/release-password');
    delivery text := pg_read_file(current_setting('sauna.credential_directory') || '/delivery-password');
BEGIN
    IF customer !~ '^[A-Za-z0-9_-]{48}$' OR worker !~ '^[A-Za-z0-9_-]{48}$' OR dispatcher !~ '^[A-Za-z0-9_-]{48}$'
       OR releaser !~ '^[A-Za-z0-9_-]{48}$' OR worker=customer OR dispatcher IN (worker,customer)
       OR releaser IN (customer,worker,dispatcher) OR delivery !~ '^[A-Za-z0-9_-]{48}$'
       OR delivery IN (customer,worker,dispatcher,releaser) THEN
        RAISE EXCEPTION 'Invalid test credentials';
    END IF;
    EXECUTE format('ALTER ROLE sauna_app PASSWORD %L', customer);
    EXECUTE format('ALTER ROLE sauna_cancel_east PASSWORD %L', worker);
    EXECUTE format('ALTER ROLE sauna_dispatch_east PASSWORD %L', dispatcher);
    EXECUTE format('ALTER ROLE sauna_release_east PASSWORD %L', releaser);
    EXECUTE format('ALTER ROLE sauna_delivery_test PASSWORD %L', delivery);
END;
$body$;
SQL
rm "$run_dir"/{customer-password,cancellation-password,dispatch-password,release-password,delivery-password,session-digests}
pg_ctl --pgdata="$cluster" --mode=fast --wait stop > /dev/null
: > "$cluster/pg_ident.conf"
cat > "$cluster/pg_hba.conf" <<'CONF'
local all postgres peer
local all all reject
host sauna_cancellation_worker_test sauna_app,sauna_cancel_east,sauna_dispatch_east,sauna_release_east,sauna_delivery_test 0.0.0.0/0 scram-sha-256
host all all 0.0.0.0/0 reject
host all all ::0/0 reject
CONF
start_cluster "$listen"
[[ $(query postgres postgres -c 'SHOW data_directory') == "$cluster" ]]
[[ $(query postgres postgres -c 'SHOW listen_addresses') == "$listen" ]]
[[ $(query postgres postgres -c 'SHOW sauna.cancellation_run') == "$owner" ]]
[[ $(query postgres postgres -c "SELECT count(*) FILTER (WHERE error IS NOT NULL)=0
    AND count(*) FILTER (WHERE type <> 'local' AND auth_method <> 'reject')=1
    AND count(*) FILTER (WHERE type='host' AND auth_method='scram-sha-256'
        AND database=ARRAY['sauna_cancellation_worker_test']
        AND user_name=ARRAY['sauna_app','sauna_cancel_east','sauna_dispatch_east','sauna_release_east','sauna_delivery_test'])=1
    FROM pg_hba_file_rules") == t ]]
reject_login() {
    if PGSSLMODE=disable PGGSSENCMODE=disable PGCONNECT_TIMEOUT=3 psql --no-password --no-psqlrc \
        --host=127.0.0.1 --username="$1" --dbname="$2" -c 'SELECT 1' > "$run_dir/denied.log" 2>&1; then
        exit 1
    fi
    grep -Fq 'pg_hba.conf rejects connection' "$run_dir/denied.log"
}
reject_login sauna_app postgres
reject_login sauna_cancel_east postgres
reject_login sauna_dispatch_east postgres
reject_login sauna_release_east postgres
reject_login sauna_delivery_test postgres
for role in sauna_admin sauna_cancel_west sauna_checkout_east sauna_cancel_install sauna_cancellation_owner \
    sauna_dispatch_install sauna_dispatch_owner sauna_dispatch_west \
    sauna_release_install sauna_release_owner sauna_release_west postgres; do
    reject_login "$role" "$database"
done
touch /tmp/sauna-integration-ready
while sleep 30; do :; done
'''


def create_sessions(directory, private):
    # Run IDs are visible to both roles. Only the host test gets the
    # independent synthetic tokens. The VM receives their digests.
    def new_file(path):
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        return os.fdopen(fd, 'wb')

    sessions = directory / 'customer-sessions'
    digests = private / 'session-digests'
    with new_file(sessions) as host, new_file(digests) as guest:
        # The customer sessions come first, then the staff sessions of the same people.
        for origin in ('http://localhost:5173', 'http://localhost:5174'):
            for number in range(1, 31):
                token = secrets.token_bytes(32)
                host.write(token)
                person = f'02000002-0000-4000-8000-{number:012d}'
                guest.write(f'{person}\t{origin}\t{hashlib.sha256(token).hexdigest()}\n'.encode('ascii'))
    return sessions, digests


def run_swift(args, root, customer, cancellation, dispatch, release, delivery, sessions, owner):
    return worker_database.run_suite(args, root, suite='CancellationWorkerDatabaseTests',
                                     variables={'SAUNA_CANCELLATION_TEST_CUSTOMER_FILE': str(customer),
                                                'SAUNA_CANCELLATION_TEST_WORKER_FILE': str(cancellation),
                                                'SAUNA_CANCELLATION_TEST_DISPATCH_FILE': str(dispatch),
                                                'SAUNA_CANCELLATION_TEST_RELEASE_FILE': str(release),
                                                'SAUNA_CANCELLATION_TEST_DELIVERY_FILE': str(delivery),
                                                'SAUNA_CANCELLATION_TEST_SESSIONS_FILE': str(sessions),
                                                'SAUNA_CANCELLATION_TEST_RUN': owner},
                                     receipt=f'cancellation-worker-verified {owner}')
