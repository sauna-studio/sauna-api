#!/usr/bin/env bash
# Sourced by confirmation_replay.sh only after the dedicated worker path has exited.
: "${database:?Missing replay database}" "${run_dir:?Missing replay directory}"
[[ $database == sauna_atlas_replay && $(id -un) == postgres ]]
[[ $(query postgres -c 'SHOW listen_addresses') == '' && $(query postgres -c 'SHOW data_directory') == "$run_dir/cluster" ]]
query postgres <<'SQL'
CREATE ROLE sauna_cancel_install LOGIN NOINHERIT;
GRANT sauna_cancellation_owner TO sauna_cancel_install WITH INHERIT FALSE, SET TRUE, ADMIN FALSE;
CREATE ROLE sauna_cancel_east LOGIN NOINHERIT;
CREATE ROLE sauna_cancel_west LOGIN NOINHERIT;
CREATE ROLE sauna_cancel_unused LOGIN NOINHERIT;
SQL
query sauna_admin -c "BEGIN;
    CREATE SCHEMA customer_cancellation;
    REVOKE ALL ON SCHEMA customer_cancellation FROM PUBLIC;
    GRANT CREATE ON SCHEMA customer_cancellation TO sauna_cancellation_owner;
    $(cat "$run_dir/db/cancellation/001_grants.sql")
    COMMIT;"
for actor in sauna_cancel_east sauna_cancel_west sauna_cancel_unused sauna_cancel_install; do
    if psql --no-psqlrc --no-password --host="$run_dir/socket" --dbname=sauna_ci_dev --username="$actor" \
        -c "SELECT 1" > "$run_dir/cancel-denial.log" 2>&1; then exit 1; fi
    grep -Fq 'pg_hba.conf rejects connection' "$run_dir/cancel-denial.log"
done

verify_cancellation_owner() {
    local checked specific account=${1:?Missing account}
    case "$account" in
    sauna_cancellation_owner)
        specific="
            ('reservation_items','product_name_snapshot',NULL,NULL),
            ('checkout_attempts','refund_started_at',NULL,NULL),
            ('checkout_refund_evidence','kind',NULL,NULL),
            ('checkout_completion_observations','facility_id reservation_id',NULL,NULL),
            ('checkout_refund_history','previous_state state',NULL,NULL),
            ('cancellation_refund_dispatches','facility_id reservation_id request_id authorized_at',NULL,NULL),
            ('cancellation_refund_results','facility_id reservation_id request_id result resolved_at',NULL,NULL),
            ('cancellation_refund_stops','facility_id reservation_id reason',NULL,NULL),
            ('cancellation_refund_resolutions','facility_id reservation_id number outcome problems recorded_by recorded_at',NULL,
                'facility_id reservation_id number outcome problems recorded_by recorded_at'),
            ('cancellation_release_decisions','facility_id reservation_id',NULL,
                'facility_id reservation_id request_id hold_id resolution decided_by decided_at'),
            ('facility_staff_names','facility_id user_id name',NULL,NULL),
            ('cancellation_request_roles','role_oid role_name facility_id enabled','role_oid',NULL),
            ('auth_sessions','token_hash user_id credential_id origin created_at expires_at revoked_at','revoked_at',NULL),
            ('passkey_credentials','id user_id created_at revoked_at','revoked_at',NULL),
            ('inventory_claims','facility_id id product_id product_kind resource_id resource_capacity starts_at ends_at seat_slots created_at released_at','id',NULL),
            ('reservation_cancellations','facility_id reservation_id request_id user_id hold_id currency total_minor fee_minor refund_minor accepted_at first_use_at decided_by closure_reason',NULL,'facility_id reservation_id request_id user_id hold_id payment_id currency total_minor reservation_created_at checkout_created_at hold_expires_at confirmed_at policy_effective_at customer_rule first_item_id first_use_at accepted_at fee_minor refund_minor decided_by closure_reason'),
            ('facility_memberships','facility_id user_id role status','created_at',NULL),
            ('inventory_blocks','facility_id resource_id starts_at ends_at released_at',NULL,NULL),
            ('cancellation_claim_snapshots','facility_id reservation_id request_id hold_id quote_id position item_id claim_id product_id product_kind resource_id resource_capacity starts_at ends_at seat_slots claim_created_at people tents unit_price_minor quantity total_minor',NULL,'facility_id reservation_id request_id hold_id quote_id position item_id claim_id product_id product_kind resource_id resource_capacity starts_at ends_at seat_slots claim_created_at people tents unit_price_minor quantity total_minor')"
        ;;
    sauna_release_owner)
        specific="
            ('cancellation_release_roles','role_oid role_name facility_id enabled','role_oid',NULL),
            ('inventory_claims','facility_id id product_id product_kind resource_id resource_capacity starts_at ends_at seat_slots created_at released_at','released_at',NULL),
            ('reservation_cancellations','facility_id reservation_id request_id user_id hold_id payment_id currency total_minor reservation_created_at checkout_created_at hold_expires_at confirmed_at policy_effective_at customer_rule first_item_id first_use_at accepted_at fee_minor refund_minor decided_by',NULL,NULL),
            ('cancellation_claim_snapshots','facility_id reservation_id request_id hold_id quote_id position item_id claim_id product_id product_kind resource_id resource_capacity starts_at ends_at seat_slots claim_created_at people tents unit_price_minor quantity total_minor',NULL,NULL),
            ('cancellation_refund_starts','facility_id reservation_id request_id refund_minor accepted_at refund_key started_at',NULL,NULL),
            ('cancellation_refund_targets','facility_id reservation_id request_id refund_key started_at refund_minor payment_id currency checkout_created_at expires_at paid_at','reservation_id',NULL),
            ('cancellation_refund_dispatches','facility_id reservation_id request_id refund_key started_at authorized_at',NULL,NULL),
            ('cancellation_refund_stops','facility_id reservation_id',NULL,NULL),
            ('refund_bindings','facility_id reservation_id request_id payment_id expires_at paid_at refund_id',NULL,NULL),
            ('cancellation_refund_results','facility_id reservation_id request_id refund_minor accepted_at result resolved_at refund_key started_at refund_id',NULL,'facility_id reservation_id request_id refund_minor accepted_at result resolved_at'),
            ('cancellation_release_decisions','facility_id reservation_id request_id hold_id decided_at',NULL,NULL),
            ('cancellation_decided_releases','facility_id reservation_id decided_at released_at',NULL,'facility_id reservation_id decided_at released_at'),
            ('cancellation_inventory_releases','facility_id reservation_id request_id hold_id resolved_at released_at',NULL,'facility_id reservation_id request_id hold_id resolved_at released_at')"
        ;;
    sauna_dispatch_owner)
        specific="
            ('cancellation_refund_roles','role_oid role_name facility_id enabled','role_oid',NULL),
            ('inventory_claims','facility_id id product_id product_kind resource_id resource_capacity starts_at ends_at seat_slots created_at released_at','id',NULL),
            ('reservation_cancellations','facility_id reservation_id request_id user_id hold_id payment_id currency total_minor reservation_created_at checkout_created_at hold_expires_at confirmed_at policy_effective_at customer_rule first_item_id first_use_at accepted_at fee_minor refund_minor decided_by',NULL,NULL),
            ('cancellation_claim_snapshots','facility_id reservation_id request_id hold_id quote_id position item_id claim_id product_id product_kind resource_id resource_capacity starts_at ends_at seat_slots claim_created_at people tents unit_price_minor quantity total_minor',NULL,NULL),
            ('checkout_attempts','create_key session_id',NULL,NULL),
            ('cancellation_refund_starts','facility_id reservation_id request_id refund_minor accepted_at refund_key started_at','reservation_id','facility_id reservation_id request_id refund_minor accepted_at refund_key started_at'),
            ('cancellation_refund_targets','facility_id reservation_id request_id refund_key started_at create_key session_id payment_id currency refund_minor checkout_created_at expires_at paid_at','reservation_id','facility_id reservation_id request_id refund_key started_at create_key session_id payment_id currency refund_minor checkout_created_at expires_at paid_at'),
            ('checkout_refund_evidence',NULL,NULL,'facility_id reservation_id kind charge_digest'),
            ('cancellation_refund_dispatches','facility_id reservation_id request_id refund_key started_at charge_digest authorized_at',NULL,'facility_id reservation_id request_id refund_key started_at charge_digest authorized_at'),
            ('cancellation_refund_stops','facility_id reservation_id reason',NULL,'facility_id reservation_id request_id refund_key started_at reason'),
            ('cancellation_refund_resolutions','facility_id reservation_id number outcome',NULL,NULL),
            ('cancellation_release_decisions','facility_id reservation_id',NULL,NULL),
            ('cancellation_refund_checks','facility_id reservation_id checked_at','checked_at','facility_id reservation_id checked_at'),
            ('cancellation_refund_results','facility_id reservation_id request_id refund_minor result refund_key started_at refund_id resolved_at',NULL,'facility_id reservation_id request_id refund_minor accepted_at result refund_key started_at refund_id resolved_at'),
            ('cancellation_inventory_releases','facility_id reservation_id',NULL,NULL),
            ('refund_bindings','refund_id facility_id reservation_id payment_id paid_at expires_at request_id',NULL,'refund_id facility_id reservation_id payment_id paid_at expires_at request_id')"
        ;;
    *) return 1 ;;
    esac
    checked=$(query sauna_admin -c "
        WITH allowed(rel,readable,writable,appendable) AS (VALUES
            ('facilities','id','id',NULL),
            ('inventory_holds','facility_id id user_id quote_id state created_at expires_at','id',NULL),
            ('reservations','facility_id id user_id status currency total_minor created_at','id',NULL),
            ('reservation_holds','facility_id reservation_id user_id hold_id reservation_status payment_status','reservation_id',NULL),
            ('checkout_attempts','facility_id reservation_id user_id reservation_status state payment_id currency total_minor created_at expires_at paid_at','reservation_id',NULL),
            ('cart_quotes','facility_id id user_id currency total_minor issued_at expires_at','id',NULL),
            ('cart_quote_items','facility_id quote_id position product_id kind starts_at ends_at people tents unit_price_minor units total_minor','position',NULL),
            ('reservation_items','facility_id id reservation_id product_id quantity unit_price_minor starts_at ends_at','id',NULL),
            ('reservation_item_positions','facility_id reservation_id position item_id','position',NULL),
            ('inventory_hold_claims','facility_id hold_id quote_id position claim_id','claim_id',NULL),
            ('checkout_event_receipts','facility_id reservation_id paid payment_id',NULL,NULL),
            ('checkout_confirmation_history','facility_id reservation_id kind payment_id currency total_minor created_at expires_at paid_at recorded_at',NULL,NULL),
            ('checkout_refund_evidence','facility_id reservation_id',NULL,NULL),
            ('checkout_refund_history','facility_id reservation_id',NULL,NULL),
            ('reservation_cancellation_terms','facility_id reservation_id user_id reservation_created_at policy_effective_at customer_rule closure_rule',NULL,NULL),
            ('facility_cancellation_policies','facility_id effective_at customer_rule closure_rule',NULL,NULL),
            $specific
        ), tables AS (
            SELECT oid,relname::text AS rel,relowner FROM pg_class
            WHERE relnamespace='public'::regnamespace AND relkind IN ('r','v','m','p','f')
        ), expected AS (
            SELECT rel,priv,unnest(string_to_array(cols,' ')) AS col FROM allowed
            CROSS JOIN LATERAL (VALUES ('SELECT',readable),('UPDATE',writable),('INSERT',appendable)) AS g(priv,cols)
        ), actual AS (
            SELECT t.rel,g.priv,a.attname::text AS col FROM tables t JOIN pg_attribute a ON a.attrelid=t.oid
            CROSS JOIN (VALUES ('SELECT'),('UPDATE'),('INSERT')) AS g(priv)
            WHERE a.attnum>0 AND NOT a.attisdropped
              AND has_column_privilege('$account',t.oid,a.attnum,g.priv)
        )
        SELECT NOT EXISTS (SELECT FROM tables t
            WHERE t.relowner='$account'::regrole OR
              has_table_privilege('$account',t.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
              OR has_any_column_privilege('$account',t.oid,'REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION'))
          AND NOT EXISTS (TABLE actual EXCEPT TABLE expected)
          AND NOT EXISTS (TABLE expected EXCEPT TABLE actual)")
    [[ $checked == t ]]
}
verify_cancellation_owner sauna_cancellation_owner
query sauna_admin -c 'GRANT SELECT (sign_count) ON public.passkey_credentials TO sauna_cancellation_owner'
if verify_cancellation_owner sauna_cancellation_owner; then exit 1; fi
query sauna_admin -c 'REVOKE SELECT (sign_count) ON public.passkey_credentials FROM sauna_cancellation_owner'
verify_cancellation_owner sauna_cancellation_owner

# Replacing a role with one of the same name must not inherit its old scope.
query sauna_admin -c "$(cat "$run_dir/scripts/fixtures/cancellation_requests.sql")"
query postgres <<'SQL'
ALTER ROLE sauna_cancel_unused RENAME TO sauna_cancel_retired;
ALTER ROLE sauna_cancel_retired NOLOGIN;
CREATE ROLE sauna_cancel_unused LOGIN NOINHERIT;
SQL
query sauna_admin -c 'GRANT USAGE ON SCHEMA customer_cancellation TO sauna_cancel_east,sauna_cancel_west,sauna_cancel_unused'
cancel_target='uuid,uuid,uuid,uuid,bytea'
preview_signature="customer_cancellation.preview(uuid,uuid,uuid,bytea)"
accept_signature="customer_cancellation.accept($cancel_target,text,bigint,bigint)"
receipt_signature="customer_cancellation.outcome($cancel_target)"
history_signature="customer_cancellation.reservations(uuid,uuid,bytea,uuid,uuid,integer)"
look_signature="customer_cancellation.facility_preview(uuid,uuid,uuid,bytea)"
decide_signature="customer_cancellation.facility_accept($cancel_target,text,text,bigint)"
decided_signature="customer_cancellation.facility_outcome($cancel_target)"
refunds_signature="customer_cancellation.facility_refunds(uuid,uuid,bytea,boolean,timestamptz,uuid,integer)"
resolve_signature="customer_cancellation.facility_resolve_refund(uuid,uuid,uuid,bytea,integer,text[],text)"
seats_signature="customer_cancellation.facility_release_seats(uuid,uuid,uuid,bytea,integer)"
install_cancellation() {
    query sauna_cancel_install -c "BEGIN;
        SET LOCAL ROLE sauna_cancellation_owner;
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
            customer_cancellation.claims_match(uuid,uuid,uuid,uuid) TO sauna_release_owner,sauna_dispatch_owner;
        GRANT EXECUTE ON FUNCTION $preview_signature,$accept_signature,$receipt_signature,$history_signature,
            $look_signature,$decide_signature,$decided_signature,$refunds_signature,
            $resolve_signature,$seats_signature
            TO sauna_cancel_east,sauna_cancel_west,sauna_cancel_unused;
        COMMIT;"
}
cancel_definitions() {
    query sauna_admin -c "SELECT pg_get_functiondef(oid) FROM pg_proc
        WHERE pronamespace='customer_cancellation'::regnamespace ORDER BY proname"
}
verify_cancellation_functions() {
    local checked
    local shared="ARRAY(SELECT oid FROM pg_roles WHERE rolname IN ('sauna_cancellation_owner','sauna_release_owner','sauna_dispatch_owner') ORDER BY oid)"
    checked=$(query sauna_admin -c "
        WITH functions AS (
            SELECT p.* FROM pg_proc p WHERE pronamespace='customer_cancellation'::regnamespace
        ), access AS (
            SELECT p.oid, array_agg(a.grantee ORDER BY a.grantee) AS grantees,
                   bool_and(a.privilege_type='EXECUTE' AND NOT a.is_grantable AND a.grantor=p.proowner) AS restricted
            FROM functions p, aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a GROUP BY p.oid
        )
        SELECT (SELECT count(*) FROM functions)=27 AND count(*)=27 AND bool_and((
            p.proowner='sauna_cancellation_owner'::regrole
            AND p.proconfig IS NOT DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']
            AND a.restricted AND NOT p.proleakproof
            AND CASE
                WHEN p.oid='customer_cancellation.reservations(uuid,uuid,bytea,uuid,uuid,integer)'::regprocedure THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','customer','proof','booking','anchor','page_size'] ||
                        ARRAY['booking_id','hold_id','booked_at','expires_at','currency','total_minor','reservation_state',
                              'payment_state','refund_state','needs_review','checkout_action','cancellation_action','by_facility','refund_handling','has_more','item_position',
                              'product_id','product_name','starts_at','ends_at','quantity','unit_price_minor']
                    AND p.proallargtypes=ARRAY(SELECT unnest(p.proargtypes)) ||
                        ARRAY['uuid','uuid','timestamptz','timestamptz','text','bigint','text','text','text','boolean',
                              'text','text','boolean','text','boolean','integer','uuid','text','timestamptz','timestamptz','integer','bigint']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,i,i,i,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t}'
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_cancellation_owner','sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused')
                        ORDER BY oid)
                WHEN p.oid='customer_cancellation.history_rows(uuid,uuid,bytea,uuid,uuid,integer,timestamptz)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','customer','proof','booking','anchor','page_size','instant'] ||
                        ARRAY['booking_id','hold_id','booked_at','expires_at','currency','total_minor','reservation_state',
                              'payment_state','refund_state','needs_review','checkout_action','cancellation_action','by_facility','refund_handling','has_more','item_position',
                              'product_id','product_name','starts_at','ends_at','quantity','unit_price_minor']
                    AND p.proallargtypes=ARRAY(SELECT unnest(p.proargtypes)) ||
                        ARRAY['uuid','uuid','timestamptz','timestamptz','text','bigint','text','text','text','boolean',
                              'text','text','boolean','text','boolean','integer','uuid','text','timestamptz','timestamptz','integer','bigint']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,i,i,i,i,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t,t}'
                    AND a.grantees=ARRAY[p.proowner]
                WHEN p.oid='customer_cancellation.history_lines(uuid,uuid,uuid,bigint)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','booking','quote','expected_total'] ||
                        ARRAY['item_position',
                              'product_id','product_name','starts_at','ends_at','quantity','unit_price_minor']
                    AND p.proallargtypes=ARRAY(SELECT unnest(p.proargtypes)) ||
                        ARRAY['integer','uuid','text','timestamptz','timestamptz','integer','bigint']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,i,t,t,t,t,t,t,t}'
                    AND a.grantees=ARRAY[p.proowner]
                WHEN p.oid='customer_cancellation.history_customer(uuid,bytea,timestamptz)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND NOT p.proretset AND a.grantees=ARRAY[p.proowner]
                    AND p.prorettype='boolean'::regtype
                WHEN p.oid='$preview_signature'::regprocedure THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','booking','customer','proof',
                                           'currency','fee_minor','refund_minor','customer_rule','first_use']
                    AND p.proallargtypes=ARRAY(SELECT unnest(p.proargtypes)) ||
                        ARRAY['text','bigint','bigint','text','timestamptz']::regtype[]::oid[]
                    AND p.proargmodes::text='{i,i,i,i,t,t,t,t,t}'
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_cancellation_owner','sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused')
                        ORDER BY oid)
                WHEN p.oid IN ('$look_signature'::regprocedure,'$decide_signature'::regprocedure,'$decided_signature'::regprocedure) THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=CASE p.proname
                        WHEN 'facility_preview' THEN ARRAY['requested','booking','staff','proof','state','currency','total_minor',
                            'refund_minor','first_use','accepted_at','by_facility','unblocked_claims']
                        ELSE ARRAY['requested','booking','application','staff','proof'] ||
                            (CASE WHEN p.proname='facility_accept' THEN ARRAY['cause','expected_currency','expected_refund']
                                 ELSE ARRAY[]::text[] END) || ARRAY['currency','refund_minor','reason','accepted_at'] END
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_cancellation_owner','sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused')
                        ORDER BY oid)
                WHEN p.oid='$refunds_signature'::regprocedure THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','staff','proof','only_attention','after_accepted','after_booking','page_size',
                        'booking_id','accepted_at','by_facility','first_use','currency','total_minor','refund_minor',
                        'refund_state','attention','resolved_at','paid_at',
                        'problems','revision','outcome','recorded_at','recorded_by','recorded_name','covered','seats']
                    AND p.proallargtypes=ARRAY(SELECT unnest(p.proargtypes)) ||
                        ARRAY['uuid','timestamptz','boolean','timestamptz','text','bigint','bigint','text','text','timestamptz','timestamptz',
                              'text[]','integer','text','timestamptz','uuid','text','boolean','text']::regtype[]::oid[]
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_cancellation_owner','sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused')
                        ORDER BY oid)
                WHEN p.oid='$resolve_signature'::regprocedure THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','booking','staff','proof','seen_revision','seen_problems','decision','revision','recorded_at']
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_cancellation_owner','sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused')
                        ORDER BY oid)
                WHEN p.oid='$seats_signature'::regprocedure THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='timestamptz'::regtype
                    AND p.proargnames=ARRAY['requested','booking','staff','proof','seen_revision','decided_at']
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_cancellation_owner','sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused')
                        ORDER BY oid)
                WHEN p.oid='customer_cancellation.resolution_covers(text,text[],text[])'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='i' AND NOT p.proretset AND a.grantees=ARRAY[p.proowner]
                    AND p.prorettype='boolean'::regtype
                WHEN p.oid='customer_cancellation.refund_status(uuid,uuid,timestamptz)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND p.proretset AND a.grantees=ARRAY[p.proowner]
                    AND p.prorettype='record'::regtype
                WHEN p.oid='customer_cancellation.offer(uuid,uuid,uuid,bytea)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='v' AND p.proretset AND a.grantees=ARRAY[p.proowner]
                    AND p.prorettype='record'::regtype
                WHEN p.oid IN ('$accept_signature'::regprocedure,'$receipt_signature'::regprocedure) THEN
                    p.prosecdef AND p.provolatile='v' AND p.proretset AND p.prorettype='record'::regtype
                    AND p.proargnames=ARRAY['requested','booking','application','customer','proof'] ||
                        (CASE WHEN p.proname='accept' THEN ARRAY['expected_currency','expected_fee','expected_refund']
                             ELSE ARRAY[]::text[] END) || ARRAY['currency','fee_minor','refund_minor','accepted_at']
                    AND p.proallargtypes=ARRAY(SELECT unnest(p.proargtypes)) ||
                        ARRAY['text','bigint','bigint','timestamptz']::regtype[]::oid[]
                    AND p.proargmodes::text=CASE WHEN p.proname='accept' THEN '{i,i,i,i,i,i,i,i,t,t,t,t}'
                                                ELSE '{i,i,i,i,i,t,t,t,t}' END
                    AND a.grantees=ARRAY(SELECT oid FROM pg_roles WHERE rolname IN
                        ('sauna_cancellation_owner','sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused')
                        ORDER BY oid)
                WHEN p.oid='customer_cancellation.current_claims(uuid,uuid,uuid,uuid)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND p.proretset AND a.grantees=$shared
                    AND p.prorettype='public.cancellation_claim_snapshots'::regtype
                WHEN p.oid IN ('customer_cancellation.claims_match(uuid,uuid,uuid,uuid)'::regprocedure,
                               'customer_cancellation.payment_clear(uuid,uuid,text,boolean)'::regprocedure) THEN
                    NOT p.prosecdef AND p.provolatile='s' AND NOT p.proretset AND a.grantees=$shared
                    AND p.prorettype='boolean'::regtype
                WHEN p.oid='customer_cancellation.booking_basis(uuid,uuid,uuid,boolean)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='s' AND p.proretset AND a.grantees=$shared
                    AND p.prorettype='record'::regtype
                WHEN p.oid='customer_cancellation.lock_booking(uuid,uuid,uuid)'::regprocedure THEN
                    NOT p.prosecdef AND p.provolatile='v' AND NOT p.proretset AND a.grantees=$shared
                    AND p.prorettype='boolean'::regtype
                WHEN p.oid IN ('customer_cancellation.require_facility(uuid)'::regprocedure,
                               'customer_cancellation.lock_scope(uuid)'::regprocedure,
                               'customer_cancellation.owns_booking(uuid,uuid,uuid,bytea,timestamptz)'::regprocedure,
                               'customer_cancellation.lock_customer(uuid,bytea)'::regprocedure,
                               'customer_cancellation.staff_allows(uuid,uuid,bytea,boolean,timestamptz)'::regprocedure,
                               'customer_cancellation.lock_staff(uuid,uuid,bytea)'::regprocedure)
                    THEN NOT p.prosecdef AND NOT p.proretset AND a.grantees=ARRAY[p.proowner]
                ELSE false END) IS TRUE)
        FROM functions p JOIN access a ON a.oid=p.oid")
    [[ $checked == t && $(cancel_definitions) == "$original_cancellation" ]]
}
install_cancellation
original_cancellation=$(cancel_definitions)
[[ -n $original_cancellation ]]
verify_cancellation_functions
query sauna_cancel_install -c "SET ROLE sauna_cancellation_owner; GRANT EXECUTE ON FUNCTION $receipt_signature TO sauna_app"
install_cancellation
if verify_cancellation_functions; then exit 1; fi
query sauna_cancel_install -c "SET ROLE sauna_cancellation_owner; REVOKE EXECUTE ON FUNCTION $receipt_signature FROM sauna_app"
query sauna_cancel_install -c "SET ROLE sauna_cancellation_owner; GRANT EXECUTE ON FUNCTION $history_signature TO sauna_app"
if verify_cancellation_functions; then exit 1; fi
query sauna_cancel_install -c "SET ROLE sauna_cancellation_owner; REVOKE EXECUTE ON FUNCTION $history_signature FROM sauna_app"
verify_cancellation_functions
query sauna_admin -c 'REVOKE CREATE ON SCHEMA customer_cancellation FROM sauna_cancellation_owner'

cancel_east='02000000-0000-4000-8000-000000000001'
cancel_west='02000000-0000-4000-8000-000000000002'
cancellation_case() {
    local suffix
    suffix=$(printf '%012d' "$1")
    site=$cancel_east
    case "$1" in 18|20|22|36|38|60) site=$cancel_west ;; esac
    booking="02000001-0000-4000-8000-$suffix"
    customer="02000002-0000-4000-8000-$suffix"
    request="02000003-0000-4000-8000-$suffix"
    proof="sha256(convert_to('customer-$1','UTF8'))"
    identifiers="'$site','$booking','$request','$customer'"
    args="$identifiers,$proof"
    preview_call="customer_cancellation.preview('$site','$booking','$customer',$proof)"
    preview="SELECT currency,fee_minor,refund_minor,customer_rule FROM $preview_call"
    receipt="SELECT currency,fee_minor,refund_minor FROM customer_cancellation.outcome($args)"
    accept="SELECT currency,fee_minor,refund_minor FROM customer_cancellation.accept($args,'JPY',0,1000)"
    kept="SELECT currency,fee_minor,refund_minor FROM customer_cancellation.accept($args,'JPY',1000,0)"
    saved="SELECT count(*) FROM public.reservation_cancellations WHERE facility_id='$site' AND reservation_id='$booking'"
}

# This is the last point at which the isolated installer can test
# internal helpers. Never expose their results to a cancellation login.
verify_allocation_capture() {
    local held live_match snapshot_count free_claim changed other_room extra first_claim original_room live_table
    query sauna_admin -c "$(cat "$run_dir/scripts/fixtures/cancellation_allocations.sql")"
    cancellation_case 29
    held=$(query sauna_admin -c "SELECT hold_id FROM public.reservation_holds WHERE facility_id='$site' AND reservation_id='$booking'")
    live_match="SET ROLE sauna_cancellation_owner;
        SELECT customer_cancellation.claims_match('$site','$booking','$request','$held')"
    snapshot_count="SELECT count(*) FROM public.cancellation_claim_snapshots WHERE facility_id='$site' AND reservation_id='$booking'"
    free_claim=$(query sauna_admin -c "SELECT claim_id FROM public.inventory_hold_claims
        WHERE facility_id='$site' AND hold_id='$held' AND position=2")

    # A future claim must not be priced even when the other five match.
    query sauna_admin -c "UPDATE public.inventory_claims SET created_at=clock_timestamp()+interval '1 day'
        WHERE facility_id='$site' AND id='$free_claim'"
    assert_result sauna_cancel_east "$preview" ''
    assert_result sauna_cancel_east "$kept" ''
    assert_result sauna_admin "$saved" 0
    assert_result sauna_admin "$snapshot_count" 0
    query sauna_admin -c "UPDATE public.inventory_claims c SET created_at=h.created_at
        FROM public.inventory_holds h WHERE c.facility_id='$site' AND c.id='$free_claim'
        AND h.facility_id=c.facility_id AND h.id='$held'"
    assert_result sauna_cancel_east "$preview" 'JPY|1000|0|at_least_24_hours_before'
    assert_result sauna_admin "$saved" 0
    assert_result sauna_admin "$snapshot_count" 0

    # A valid offer does not prove that every snapshot row was saved.
    # Skip just the free seat so five writes must roll back with the parent.
    query sauna_admin -c "BEGIN;
        CREATE FUNCTION public.skip_free_seat() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
            SET search_path=pg_catalog,pg_temp AS 'BEGIN RETURN NULL; END;';
        REVOKE ALL ON FUNCTION public.skip_free_seat() FROM PUBLIC;
        CREATE TRIGGER skip_free_seat BEFORE INSERT ON public.cancellation_claim_snapshots
            FOR EACH ROW WHEN (NEW.claim_id='$free_claim') EXECUTE FUNCTION public.skip_free_seat(); COMMIT;"
    assert_result sauna_cancel_east "$kept" ''
    assert_result sauna_admin "$saved" 0
    assert_result sauna_admin "$snapshot_count" 0
    query sauna_admin -c 'DROP TRIGGER skip_free_seat ON public.cancellation_claim_snapshots;
        DROP FUNCTION public.skip_free_seat()'

    # A storage error must also roll back the parent. This constraint
    # only exists on the socket fixture and cannot reach a persistent DB.
    query sauna_admin -c "ALTER TABLE public.cancellation_claim_snapshots ADD CONSTRAINT reject_free_claim
        CHECK (claim_id<>'$free_claim') NOT VALID"
    if query sauna_cancel_east -c "$kept" > "$run_dir/reject-free.log" 2>&1; then exit 1; fi
    grep -Fq 'ERROR:  23514:' "$run_dir/reject-free.log"
    grep -Fq 'reject_free_claim' "$run_dir/reject-free.log"
    query sauna_admin -c 'ALTER TABLE public.cancellation_claim_snapshots DROP CONSTRAINT reject_free_claim'
    assert_result sauna_admin "$saved" 0
    assert_result sauna_admin "$snapshot_count" 0

    assert_result sauna_cancel_east "$kept" 'JPY|1000|0'
    assert_result sauna_admin "$snapshot_count" 6
    assert_result sauna_cancel_install "$live_match" t
    assert_result sauna_admin "SELECT count(*)=6 AND count(*) FILTER (WHERE s.total_minor=0)=3
        AND count(*) FILTER (WHERE s.product_kind='shared_sauna' AND s.quantity=2 AND s.people=2)=4
        AND count(*) FILTER (WHERE s.product_kind='private_sauna' AND s.quantity=1 AND s.tents=0
                             AND lower_inf(s.seat_slots) AND upper_inf(s.seat_slots))=1
        AND count(*) FILTER (WHERE s.product_kind='overnight_tent' AND s.quantity=2 AND s.tents=1
                             AND lower_inf(s.seat_slots) AND upper_inf(s.seat_slots))=1
        AND bool_and(s.product_id=c.product_id AND s.product_kind=c.product_kind AND s.resource_id=c.resource_id
                     AND s.resource_capacity=c.resource_capacity AND s.seat_slots=c.seat_slots
                     AND s.starts_at=c.starts_at AND s.ends_at=c.ends_at AND s.claim_created_at=c.created_at
                     AND s.unit_price_minor=q.unit_price_minor AND s.quantity=q.units AND s.total_minor=q.total_minor
                     AND s.people=q.people AND s.tents=q.tents)
        FROM public.cancellation_claim_snapshots s
        JOIN public.inventory_hold_claims hc USING (facility_id,hold_id,quote_id,position,claim_id)
        JOIN public.reservation_item_positions p USING (facility_id,reservation_id,position,item_id)
        JOIN public.inventory_claims c ON c.facility_id=s.facility_id AND c.id=s.claim_id
        JOIN public.cart_quote_items q ON q.facility_id=s.facility_id AND q.quote_id=s.quote_id AND q.position=s.position
        WHERE s.facility_id='$site' AND s.reservation_id='$booking' AND s.request_id='$request' AND s.hold_id='$held'" t

    live_table="public.cancellation_claim_snapshots WHERE facility_id='$site' AND reservation_id='$booking' AND position=0"
    first_claim=$(query sauna_admin -c "SELECT claim_id FROM $live_table AND lower(seat_slots)=0")
    original_room=$(query sauna_admin -c "SELECT resource_id FROM $live_table AND lower(seat_slots)=0")
    other_room=$(query sauna_admin -c "SELECT resource_id FROM $live_table AND lower(seat_slots)=1")
    changed="WHERE facility_id='$site' AND id='$first_claim'"
    query sauna_admin -c "UPDATE public.inventory_claims SET seat_slots=int4range(1,2) $changed"
    assert_result sauna_cancel_install "$live_match" f
    assert_result sauna_cancel_east "$kept" 'JPY|1000|0'
    assert_result sauna_cancel_east "$receipt" 'JPY|1000|0'
    assert_result sauna_admin "SELECT count(*) FROM $live_table AND claim_id='$first_claim' AND seat_slots=int4range(0,1)" 1
    query sauna_admin -c "UPDATE public.inventory_claims SET seat_slots=int4range(0,1),resource_id='$other_room' $changed"
    assert_result sauna_cancel_install "$live_match" f
    query sauna_admin -c "UPDATE public.inventory_claims SET resource_id='$original_room' $changed"
    assert_result sauna_cancel_install "$live_match" t
    query sauna_admin -c "UPDATE public.inventory_claims SET created_at=created_at-interval '1 second' $changed"
    assert_result sauna_cancel_install "$live_match" f
    query sauna_admin -c "UPDATE public.inventory_claims SET created_at=created_at+interval '1 second',
        released_at=clock_timestamp() $changed"
    assert_result sauna_cancel_install "$live_match" f
    query sauna_admin -c "UPDATE public.inventory_claims SET released_at=NULL $changed"
    assert_result sauna_cancel_install "$live_match" t
    query sauna_admin -c "UPDATE public.cart_quotes SET total_minor=999 WHERE facility_id='$site' AND user_id='$customer'"
    assert_result sauna_cancel_install "$live_match" f
    query sauna_admin -c "UPDATE public.cart_quotes SET total_minor=1000 WHERE facility_id='$site' AND user_id='$customer'"
    assert_result sauna_cancel_install "$live_match" t
    query sauna_admin -c "UPDATE public.cart_quotes SET currency='USD' WHERE facility_id='$site' AND user_id='$customer'"
    assert_result sauna_cancel_install "$live_match" f
    query sauna_admin -c "UPDATE public.cart_quotes SET currency='JPY' WHERE facility_id='$site' AND user_id='$customer'"
    assert_result sauna_cancel_install "$live_match" t

    extra=$(query sauna_admin -c 'SELECT gen_random_uuid()')
    query sauna_admin -c "INSERT INTO public.inventory_claims
        SELECT facility_id,'$extra',product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,
               int4range(1,2),created_at,NULL FROM public.inventory_claims $changed;
        INSERT INTO public.inventory_hold_claims SELECT facility_id,hold_id,quote_id,position,'$extra'
        FROM public.inventory_hold_claims WHERE facility_id='$site' AND claim_id='$first_claim'"
    assert_result sauna_cancel_install "$live_match" f
    query sauna_admin -c "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE facility_id='$site' AND id='$extra'"
    assert_result sauna_cancel_install "$live_match" f
    query sauna_admin -c "DELETE FROM public.inventory_hold_claims WHERE facility_id='$site' AND claim_id='$extra';
        DELETE FROM public.inventory_claims WHERE facility_id='$site' AND id='$extra'"
    assert_result sauna_cancel_install "$live_match" t

    # Simulate a partial and an older, entirely absent history. Neither a
    # direct inquiry nor repeating the original request can create evidence.
    cancellation_case 30
    held=$(query sauna_admin -c "SELECT hold_id FROM public.reservation_holds WHERE facility_id='$site' AND reservation_id='$booking'")
    live_match="SET ROLE sauna_cancellation_owner;
        SELECT customer_cancellation.claims_match('$site','$booking','$request','$held')"
    snapshot_count="SELECT count(*) FROM public.cancellation_claim_snapshots WHERE facility_id='$site' AND reservation_id='$booking'"
    assert_result sauna_cancel_east "$kept" 'JPY|1000|0'
    assert_result sauna_cancel_install "$live_match" t
    query sauna_admin -c "DELETE FROM public.cancellation_claim_snapshots WHERE facility_id='$site'
        AND reservation_id='$booking' AND position=1"
    assert_result sauna_cancel_install "$live_match" f
    assert_result sauna_cancel_east "$kept" 'JPY|1000|0'
    assert_result sauna_admin "$snapshot_count" 1
    query sauna_admin -c "DELETE FROM public.cancellation_claim_snapshots WHERE facility_id='$site' AND reservation_id='$booking'"
    assert_result sauna_cancel_install "$live_match" f
    assert_result sauna_cancel_east "$receipt" 'JPY|1000|0'
    assert_result sauna_cancel_east "$kept" 'JPY|1000|0'
    assert_result sauna_admin "$snapshot_count" 0
    printf 'Cancellation history verified: seat, room, time, quantity, rollback, extra claims and missing history\n'
}
verify_allocation_capture

query postgres <<'SQL'
REVOKE sauna_cancellation_owner FROM sauna_cancel_install;
ALTER ROLE sauna_cancel_install NOLOGIN;
SQL
verify_cancellation_functions
verify_cancellation_owner sauna_cancellation_owner
verify_owner
verify_private_cancellation_tables() {
    local checked
    checked=$(query sauna_admin -c "
        SELECT NOT EXISTS (
            SELECT FROM unnest(ARRAY[
                'sauna_app','sauna_audit_reviewer','sauna_confirmation_test','sauna_confirmation_owner',
                'sauna_checkout_install','sauna_checkout_east','sauna_checkout_west','sauna_checkout_unused',
                'sauna_checkout_retired','sauna_cancel_install','sauna_cancel_east','sauna_cancel_west',
                'sauna_cancel_unused','sauna_cancel_retired'
            ]::regrole[]) AS actor(id) CROSS JOIN unnest(ARRAY[
                'public.cancellation_request_roles','public.reservation_cancellations','public.cancellation_refund_starts',
                'public.cancellation_release_roles','public.cancellation_refund_roles',
                'public.cancellation_refund_targets','public.cancellation_refund_stops',
                'public.cancellation_refund_results','public.cancellation_inventory_releases','public.cancellation_claim_snapshots'
            ]::regclass[]) AS relation(id)
            WHERE has_schema_privilege(actor.id,'customer_cancellation','CREATE')
               OR has_table_privilege(actor.id,relation.id,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
               OR has_any_column_privilege(actor.id,relation.id,'SELECT,INSERT,UPDATE,REFERENCES')
        )")
    [[ $checked == t ]]
}
verify_private_cancellation_tables
query sauna_admin -c 'GRANT SELECT (request_id) ON public.reservation_cancellations TO sauna_app'
if verify_private_cancellation_tables; then exit 1; fi
query sauna_admin -c 'REVOKE SELECT (request_id) ON public.reservation_cancellations FROM sauna_app'
verify_private_cancellation_tables
[[ $(query postgres -c "SELECT count(*) FROM pg_stat_activity WHERE usename='sauna_cancel_install'") == 0 ]]
assert_result sauna_admin "SELECT count(*) FROM pg_roles r WHERE rolname IN
    ('sauna_cancellation_owner','sauna_cancel_install','sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused','sauna_cancel_retired')
    AND NOT (rolsuper OR rolinherit OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
    AND rolcanlogin=(rolname IN ('sauna_cancel_east','sauna_cancel_west','sauna_cancel_unused'))
    AND NOT has_schema_privilege(oid,'public','CREATE')
    AND NOT has_schema_privilege(oid,'customer_cancellation','CREATE')
    AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.roleid=r.oid OR m.member=r.oid)" 6

expect_cancel_scope_denial() {
    expect_denial "$1" "$2"
    grep -Fq 'ERROR:  42501: Cancellation scope unavailable' "$run_dir/confirmation-error.log"
}
cancellation_case 1
for actor in sauna_app sauna_checkout_east sauna_checkout_west sauna_checkout_unused; do
    expect_denial "$actor" "$preview"
    expect_denial "$actor" "$accept"
    expect_denial "$actor" "$receipt"
    expect_denial "$actor" 'SET ROLE sauna_cancel_east'
done
for actor in sauna_cancel_east sauna_cancel_west sauna_cancel_unused; do
    assert_result "$actor" "SELECT current_user=session_user AND current_user='$actor' AND inet_client_addr() IS NULL
        AND NOT has_schema_privilege('checkout_confirmation','USAGE')
        AND NOT EXISTS (SELECT FROM pg_class AS c WHERE c.relnamespace='public'::regnamespace
          AND c.relkind IN ('r','p','v','m','f') AND (
            has_table_privilege(c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
            OR has_any_column_privilege(c.oid,'SELECT,INSERT,UPDATE,REFERENCES')))" t
    expect_denial "$actor" 'SET ROLE sauna_cancellation_owner'
    expect_denial "$actor" 'SET ROLE sauna_confirmation_owner'
    expect_denial "$actor" 'SET ROLE sauna_admin'
    expect_denial "$actor" 'SELECT * FROM public.reservation_cancellations'
    expect_denial "$actor" 'SELECT * FROM public.cancellation_claim_snapshots'
    expect_denial "$actor" 'SELECT * FROM customer_cancellation.current_claims(NULL,NULL,NULL,NULL)'
    expect_denial "$actor" 'SELECT customer_cancellation.claims_match(NULL,NULL,NULL,NULL)'
    expect_denial "$actor" 'SELECT customer_cancellation.payment_clear(NULL,NULL,NULL,NULL)'
    expect_denial "$actor" 'SELECT * FROM customer_cancellation.offer(NULL,NULL,NULL,NULL)'
    expect_denial "$actor" 'INSERT INTO public.reservation_cancellations DEFAULT VALUES'
    expect_denial "$actor" 'UPDATE public.cancellation_request_roles SET enabled=true'
    expect_denial "$actor" "SELECT customer_cancellation.require_facility('$site')"
done
for actor in sauna_cancel_west sauna_cancel_unused; do
    expect_cancel_scope_denial "$actor" "$preview"
    expect_cancel_scope_denial "$actor" "$accept"
    expect_cancel_scope_denial "$actor" "$receipt"
done
for level in 'REPEATABLE READ' 'SERIALIZABLE'; do
    expect_cancel_scope_denial sauna_cancel_east "BEGIN ISOLATION LEVEL $level; $preview"
    expect_cancel_scope_denial sauna_cancel_east "BEGIN ISOLATION LEVEL $level; $accept"
    expect_cancel_scope_denial sauna_cancel_east "BEGIN ISOLATION LEVEL $level; $receipt"
done
query postgres -c 'CREATE ROLE sauna_cancel_member NOLOGIN; GRANT sauna_cancel_member TO sauna_cancel_east'
expect_cancel_scope_denial sauna_cancel_east "$accept"
query postgres -c 'REVOKE sauna_cancel_member FROM sauna_cancel_east; GRANT sauna_cancel_east TO sauna_cancel_member'
expect_cancel_scope_denial sauna_cancel_east "$receipt"
query postgres -c 'REVOKE sauna_cancel_east FROM sauna_cancel_member'

full_preview='JPY|0|1000|at_least_24_hours_before'
assert_result sauna_cancel_east "$preview" "$full_preview"
first_free=$(query sauna_admin -c "SELECT starts_at FROM public.reservation_items
    WHERE facility_id='$site' AND reservation_id='$booking' AND unit_price_minor=0")
assert_result sauna_cancel_east "SELECT first_use FROM $preview_call" "$first_free"
assert_result sauna_cancel_east "$receipt" ''
for offer in "NULL,0,1000" "'JPY',NULL,1000" "'JPY',0,NULL" "'USD',0,1000" "'JPY',1,999" "'JPY',0,999"; do
    assert_result sauna_cancel_east "SELECT * FROM customer_cancellation.accept($args,$offer)" ''
done
for invalid in "NULL" "decode('00','hex')" "sha256(convert_to('staff-1','UTF8'))" "sha256(convert_to('customer-2','UTF8'))"; do
    assert_result sauna_cancel_east "SELECT * FROM customer_cancellation.preview('$site','$booking','$customer',$invalid)" ''
    assert_result sauna_cancel_east "SELECT * FROM customer_cancellation.accept($identifiers,$invalid,'JPY',0,1000)" ''
done
assert_result sauna_cancel_east "SELECT * FROM customer_cancellation.preview('$site','$booking',
    '02000002-0000-4000-8000-000000000002',sha256(convert_to('customer-2','UTF8')))" ''
assert_result sauna_cancel_east "SELECT * FROM customer_cancellation.accept('$site','$booking','$request',
    '02000002-0000-4000-8000-000000000002',sha256(convert_to('customer-2','UTF8')),'JPY',0,1000)" ''
assert_result sauna_admin "$saved" 0
race sauna_cancel_east "$accept" 'JPY|0|1000' sauna_cancel_east "$preview" ''
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_cancel_east "$receipt" 'JPY|0|1000'
assert_result sauna_cancel_east "$accept" 'JPY|0|1000'
assert_result sauna_cancel_east "$kept" ''
assert_result sauna_cancel_east "SELECT * FROM customer_cancellation.outcome('$site','$booking',gen_random_uuid(),'$customer',$proof)" ''
assert_result sauna_cancel_east "SELECT * FROM customer_cancellation.outcome($identifiers,sha256(convert_to('staff-1','UTF8')))" ''
assert_result sauna_admin "$saved" 1
assert_result sauna_admin "SELECT i.unit_price_minor,c.first_use_at=i.starts_at FROM public.reservation_cancellations c
    JOIN public.reservation_items i ON i.facility_id=c.facility_id AND i.id=c.first_item_id
    WHERE c.request_id='$request'" '0|t'
disable="UPDATE public.cancellation_request_roles SET enabled=false WHERE role_name='sauna_cancel_east'"
enable="UPDATE public.cancellation_request_roles SET enabled=true WHERE role_name='sauna_cancel_east'"
race sauna_admin "$disable" '' sauna_cancel_east "$receipt" cancellation_revoked
expect_cancel_scope_denial sauna_cancel_east "$receipt"
query sauna_admin -c "$enable"
query sauna_admin -c "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=$proof"
assert_result sauna_cancel_east "$receipt" ''
assert_result sauna_cancel_east "$accept" ''

cancellation_case 2
race sauna_admin "$disable" '' sauna_cancel_east "$preview" cancellation_revoked
query sauna_admin -c "$enable"
assert_result sauna_cancel_east "$preview" "$full_preview"
race sauna_admin "$disable" '' sauna_cancel_east "$accept" cancellation_revoked
assert_result sauna_admin "$saved" 0
query sauna_admin -c "$enable"
assert_result sauna_cancel_east "$accept" 'JPY|0|1000'

# No saved policy, manual review, already started and no confirmation.
for i in 3 4 7 8; do
    cancellation_case "$i"
    assert_result sauna_cancel_east "$preview" ''
    assert_result sauna_cancel_east "$accept" ''
    assert_result sauna_cancel_east "$kept" ''
    assert_result sauna_admin "$saved" 0
done
cancellation_case 5
assert_result sauna_cancel_east "$preview" 'JPY|0|1000|before_start'
assert_result sauna_cancel_east "$accept" 'JPY|0|1000'
cancellation_case 6
# Move the isolated fixture across the cutoff while an old offer is
# waiting. No server clock change or real-time day-long wait is needed.
move_cancel_visit() {
    local shift="interval '$1 hours'"
    printf '%s' "SELECT 1 FROM public.facilities WHERE id='$site' FOR UPDATE;
        UPDATE public.cart_quote_items SET starts_at=starts_at+$shift,ends_at=ends_at+$shift
        WHERE facility_id='$site' AND quote_id IN (
            SELECT h.quote_id FROM public.inventory_holds h JOIN public.reservation_holds l ON l.facility_id=h.facility_id AND l.hold_id=h.id
            WHERE l.facility_id='$site' AND l.reservation_id='$booking');
        UPDATE public.reservation_items SET starts_at=starts_at+$shift,ends_at=ends_at+$shift
        WHERE facility_id='$site' AND reservation_id='$booking';
        UPDATE public.inventory_claims SET starts_at=starts_at+$shift,ends_at=ends_at+$shift
        WHERE facility_id='$site' AND id IN (
            SELECT c.claim_id FROM public.inventory_hold_claims c JOIN public.reservation_holds l USING (facility_id,hold_id)
            WHERE l.facility_id='$site' AND l.reservation_id='$booking')"
}
query sauna_admin -c "$(move_cancel_visit 48)" >/dev/null
assert_result sauna_cancel_east "$preview" "$full_preview"
race sauna_admin "$(move_cancel_visit -48)" 1 sauna_cancel_east "$accept" ''
assert_result sauna_admin "$saved" 0
assert_result sauna_cancel_east "$preview" 'JPY|1000|0|at_least_24_hours_before'
assert_result sauna_cancel_east "$kept" 'JPY|1000|0'
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_cancel_east "$receipt" 'JPY|1000|0'

# Do not let a new statement after a lock wait overlook a concurrent change.
cancellation_case 9
race sauna_admin "INSERT INTO public.facility_cancellation_policies
    SELECT facility_id,reservation_created_at,customer_rule,closure_rule
    FROM public.reservation_cancellation_terms WHERE reservation_id='$booking'" '' sauna_cancel_east "$accept" ''
assert_result sauna_admin "$saved" 0
cancellation_case 10
query sauna_admin -c "INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,
    event_type,paid,payment_id) SELECT 'evt_cancel_other',facility_id,reservation_id,session_id,
    'checkout.session.completed',true,'pi_other' FROM public.checkout_attempts WHERE reservation_id='$booking'"
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_cancel_east "$accept" ''
cancellation_case 11
query sauna_admin -c "UPDATE public.reservation_items SET quantity=quantity+1 WHERE reservation_id='$booking' AND unit_price_minor=0"
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_cancel_east "$accept" ''
cancellation_case 12
race sauna_admin "UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE id IN
    (SELECT x.claim_id FROM public.inventory_hold_claims x JOIN public.reservation_holds l USING (facility_id,hold_id)
     WHERE l.reservation_id='$booking' AND x.position=1)" '' sauna_cancel_east "$accept" ''
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_admin "$saved" 0
cancellation_case 13
race sauna_admin "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=$proof" '' \
    sauna_cancel_east "$preview" ''
query sauna_admin -c "UPDATE public.auth_sessions SET revoked_at=NULL WHERE token_hash=$proof"
assert_result sauna_cancel_east "$preview" "$full_preview"
race sauna_admin "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=$proof" '' \
    sauna_cancel_east "$accept" ''
assert_result sauna_admin "$saved" 0
cancellation_case 14
race sauna_admin "UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id='$customer'" '' \
    sauna_cancel_east "$preview" ''
query sauna_admin -c "UPDATE public.passkey_credentials SET revoked_at=NULL WHERE user_id='$customer'"
assert_result sauna_cancel_east "$preview" "$full_preview"
race sauna_admin "UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id='$customer'" '' \
    sauna_cancel_east "$accept" ''
assert_result sauna_admin "$saved" 0
cancel_stop() {
    printf '%s' "INSERT INTO public.checkout_confirmation_history
        SELECT facility_id,reservation_id,'$1',event_id,session_id,payment_id,paid,currency,total_minor,
               created_at,expires_at,paid_at,NULL,clock_timestamp() FROM public.checkout_confirmation_history
        WHERE facility_id='$site' AND reservation_id='$booking' AND kind='confirmed'"
}
cancellation_case 15
race sauna_admin "$(cancel_stop dispute_observed)" '' sauna_cancel_east "$accept" ''
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_admin "$saved" 0
cancellation_case 16
race sauna_cancel_east "$accept" 'JPY|0|1000' sauna_cancel_east "$accept" 'JPY|0|1000'
assert_result sauna_admin "$saved" 1
query sauna_admin -c "$(cancel_stop refund_observed)"
assert_result sauna_cancel_east "$receipt" 'JPY|0|1000'
assert_result sauna_cancel_east "$accept" 'JPY|0|1000'
assert_result sauna_admin "SELECT count(*) FROM public.cancellation_claim_snapshots
    WHERE facility_id='$site' AND reservation_id='$booking' AND request_id='$request'" 2
cancellation_case 17
alternative="SELECT * FROM customer_cancellation.accept('$site','$booking',gen_random_uuid(),'$customer',$proof,'JPY',0,1000)"
race sauna_cancel_east "$accept" 'JPY|0|1000' sauna_cancel_east "$alternative" ''
assert_result sauna_admin "$saved" 1
cancellation_case 18
expect_cancel_scope_denial sauna_cancel_east "$preview"
assert_result sauna_cancel_west "$preview" "$full_preview"
expect_cancel_scope_denial sauna_cancel_east "$accept"
assert_result sauna_cancel_west "$accept" 'JPY|0|1000'
expect_cancel_scope_denial sauna_cancel_east "$receipt"
assert_result sauna_cancel_west "$receipt" 'JPY|0|1000'

cancellation_case 19
first_request=$request
first_accept=$accept
cancellation_case 20
other_accept="SELECT * FROM customer_cancellation.accept('$site','$booking','$first_request','$customer',$proof,'JPY',0,1000)"
race sauna_cancel_east "$first_accept" 'JPY|0|1000' sauna_cancel_west "$other_accept" ''
assert_result sauna_admin "$saved" 0

cancellation_case 21
first_request=$request
first_accept=$accept
cancellation_case 22
other_accept="SELECT currency,fee_minor,refund_minor FROM customer_cancellation.accept(
    '$site','$booking','$first_request','$customer',$proof,'JPY',0,1000)"
race sauna_cancel_east "$first_accept" 'JPY|0|1000' sauna_cancel_west "$other_accept" 'JPY|0|1000' rollback
assert_result sauna_admin "SELECT count(*) FROM public.reservation_cancellations
    WHERE facility_id='$site' AND reservation_id='$booking' AND request_id='$first_request'" 1

assert_result sauna_admin "SELECT count(*)=2 AND bool_and(facility_id='$site' AND reservation_id='$booking')
    FROM public.cancellation_claim_snapshots WHERE request_id='$first_request'" t

# Simulate a conflicting uncommitted write that did not take the request
# advisory lock. The second INSERT reaches its unique-index wait while the
# session is valid, then loses authorization before the first rolls back.
wait_for_cancellation_expiry() {
    local limit=$((SECONDS+6))
    local expired="SELECT expires_at<=clock_timestamp() FROM public.auth_sessions WHERE token_hash=$proof"
    assert_result sauna_admin "$expired" f
    until [[ $(query sauna_admin -c "$expired") == t ]]; do
        [[ $SECONDS -lt $limit ]] || exit 1
        sleep 0.05
    done
}
cancellation_case 21
assert_result sauna_cancel_east "$preview" "$full_preview"
query sauna_admin -c "UPDATE public.auth_sessions SET expires_at=clock_timestamp()+interval '3 seconds' WHERE token_hash=$proof"
race sauna_admin "SELECT 1 FROM public.facilities WHERE id='$site' FOR UPDATE" 1 \
    sauna_cancel_east "$preview" '' rollback cancellation_expiry
assert_result sauna_admin "$saved" 0
cancellation_case 23
other_insert="INSERT INTO public.reservation_cancellations
    SELECT h.facility_id,h.reservation_id,'$request',t.user_id,l.hold_id,h.kind,h.payment_id,h.currency,h.total_minor,
           t.reservation_created_at,h.created_at,h.expires_at,h.recorded_at,t.policy_effective_at,
           t.customer_rule,i.id,i.starts_at,clock_timestamp(),0,h.total_minor
    FROM public.checkout_confirmation_history h
    JOIN public.reservation_cancellation_terms t USING (facility_id,reservation_id)
    JOIN public.reservation_holds l USING (facility_id,reservation_id,user_id)
    JOIN public.reservation_items i USING (facility_id,reservation_id)
    WHERE h.reservation_id='02000001-0000-4000-8000-000000000020' AND h.kind='confirmed' AND i.unit_price_minor=0"
query sauna_admin -c "UPDATE public.auth_sessions SET expires_at=clock_timestamp()+interval '3 seconds' WHERE token_hash=$proof"
race sauna_admin "$other_insert" '' sauna_cancel_east "$accept" '' rollback cancellation_expiry
assert_result sauna_admin "$saved" 0
assert_result sauna_admin "SELECT count(*) FROM public.reservation_cancellations WHERE request_id='$request'" 0

cancellation_case 24
query sauna_admin -c "INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind)
    VALUES ('$site','$booking','observed')"
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_cancel_east "$accept" ''

# A payment recorded at the start of the same second can lack subsecond
# precision. An earlier fractional timestamp is a genuine contradiction.
cancellation_case 25
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_cancel_east "$accept" ''
assert_result sauna_admin "$saved" 0
cancellation_case 26
assert_result sauna_cancel_east "$accept" 'JPY|0|1000'
assert_result sauna_cancel_east "$receipt" 'JPY|0|1000'

assert_unrelated_request_does_not_lock() {
    local result="$run_dir/cancel-no-lock.log" pid pipe backend
    : > "$result"
    coproc RECEIPT { query "${2:-sauna_cancel_east}" > "$result" 2>&1; }
    pid=$RECEIPT_PID
    pipe=${RECEIPT[1]}
    printf '%s\n' "BEGIN; SET LOCAL idle_in_transaction_session_timeout='15s'; SET LOCAL statement_timeout='5s';" \
        "$1;" 'SELECT pg_backend_pid() AS backend' '\gset' '\echo backend-:backend' >&"$pipe"
    backend=$(wait_for_backend "$result" "$pid")
    [[ $backend =~ ^[0-9]+$ && $(cat "$result") == "backend-$backend" ]]
    assert_result sauna_admin "SELECT 1 FROM public.facilities WHERE id='$site' FOR UPDATE NOWAIT" 1
    assert_result sauna_admin "SELECT 1 FROM public.auth_sessions AS s
        JOIN public.passkey_credentials AS c ON c.user_id=s.user_id AND c.id=s.credential_id
        WHERE s.user_id='$customer' AND s.token_hash=$proof FOR UPDATE OF s,c NOWAIT" 1
    printf '%s\n' 'ROLLBACK;' '\q' >&"$pipe"
    wait "$pid"
}
assert_unrelated_request_does_not_lock "SELECT * FROM customer_cancellation.outcome('$site','$booking',gen_random_uuid(),'$customer',$proof)"
query sauna_admin -c "UPDATE public.auth_sessions SET expires_at=clock_timestamp() WHERE token_hash=$proof"
assert_unrelated_request_does_not_lock "$receipt"
assert_unrelated_request_does_not_lock "$preview"
cancellation_case 20
assert_result sauna_cancel_west "$preview" "$full_preview"
assert_unrelated_request_does_not_lock "SELECT * FROM customer_cancellation.preview('$site','$booking','$customer',
    sha256(convert_to('customer-2','UTF8')))" sauna_cancel_west
cancellation_case 27
assert_result sauna_cancel_east "$preview" ''
assert_result sauna_cancel_east "$accept" ''
assert_result sauna_admin "$saved" 0
cancellation_case 28
query sauna_admin -c "INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
    VALUES ('$site','$booking','open','refunding')"
assert_result sauna_cancel_east "$accept" ''
assert_result sauna_admin "$saved" 0

assert_result sauna_admin "SELECT count(*) FROM public.reservations r
    JOIN public.reservation_holds l ON l.facility_id=r.facility_id AND l.reservation_id=r.id AND l.user_id=r.user_id
    JOIN public.inventory_holds h ON h.facility_id=l.facility_id AND h.id=l.hold_id
    JOIN public.checkout_attempts a ON a.facility_id=r.facility_id AND a.reservation_id=r.id
    WHERE r.facility_id IN ('$cancel_east','$cancel_west') AND r.status='confirmed' AND l.payment_status='paid'
      AND h.state='confirmed' AND a.state='paid_on_time'" 60
assert_result sauna_admin "SELECT count(*) FROM public.inventory_claims
    WHERE facility_id IN ('$cancel_east','$cancel_west') AND released_at IS NULL" 123
for relation in cancellation_refund_starts cancellation_refund_results cancellation_inventory_releases; do
    assert_result sauna_admin "SELECT count(*) FROM public.$relation WHERE facility_id IN ('$cancel_east','$cancel_west')" 0
done
printf 'Customer cancellation verified: facility access, ownership, stops, concurrent requests and post-wait expiry\n'
