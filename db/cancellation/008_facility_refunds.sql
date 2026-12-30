-- What current staff may know about the refunds of accepted cancellations,
-- and what an owner or manager did about the stopped ones.
-- Leaves out the customer and every payment identifier.

-- The one place that derives the state, so that nobody can resolve a problem
-- that the list would not show.
CREATE OR REPLACE FUNCTION customer_cancellation.refund_status(requested uuid, booking uuid, instant timestamptz)
RETURNS TABLE (refund_state text, problems text[], resolved_at timestamptz, paid_at timestamptz)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $status$
    WITH records AS (
        SELECT c.accepted_at,c.refund_minor,z.result,z.resolved_at,d.authorized_at,p.paid_at,
               ARRAY(SELECT x.reason FROM public.cancellation_refund_stops AS x
                     WHERE x.facility_id=requested AND x.reservation_id=booking) AS stops,
               ARRAY(SELECT h.kind FROM public.checkout_confirmation_history AS h
                     WHERE h.facility_id=requested AND h.reservation_id=booking AND h.kind<>'confirmed') AS observed,
               EXISTS (SELECT FROM public.checkout_refund_history AS x
                       WHERE x.facility_id=requested AND x.reservation_id=booking)
                   OR EXISTS (SELECT FROM public.checkout_refund_evidence AS x
                              WHERE x.facility_id=requested AND x.reservation_id=booking AND x.kind='observed') AS refunded_elsewhere,
               EXISTS (SELECT FROM public.checkout_event_receipts AS e
                       WHERE e.facility_id=requested AND e.reservation_id=booking AND e.paid
                         AND e.payment_id IS DISTINCT FROM a.payment_id) AS paid_elsewhere,
               customer_cancellation.payment_clear(requested,booking,a.payment_id,d.authorized_at IS NOT NULL) IS TRUE AS clear,
               -- Money that a person paid in another way, stated before or after the automatic success.
               coalesce((SELECT x.outcome='refunded_otherwise' FROM public.cancellation_refund_resolutions AS x
                         WHERE x.facility_id=requested AND x.reservation_id=booking AND x.recorded_at<=z.resolved_at
                         ORDER BY x.number DESC LIMIT 1),false)
                   OR EXISTS (SELECT FROM public.cancellation_refund_resolutions AS x
                              WHERE x.facility_id=requested AND x.reservation_id=booking AND x.recorded_at>z.resolved_at
                                AND x.outcome='refunded_otherwise') AS paid_by_hand
        FROM public.reservation_cancellations AS c
        -- An acceptance always refers to this one confirmation.
        JOIN public.checkout_confirmation_history AS p ON p.facility_id=requested
          AND p.reservation_id=booking AND p.kind='confirmed'
        LEFT JOIN public.checkout_attempts AS a ON a.facility_id=requested AND a.reservation_id=booking
        LEFT JOIN public.cancellation_refund_dispatches AS d ON d.facility_id=requested
          AND d.reservation_id=booking AND d.request_id=c.request_id
        LEFT JOIN public.cancellation_refund_results AS z ON z.facility_id=requested
          AND z.reservation_id=booking AND z.request_id=c.request_id
        WHERE c.facility_id=requested AND c.reservation_id=booking
    ), states AS (
        SELECT r.*,CASE
            WHEN r.refund_minor=0 THEN 'not_required'
            -- A later stop cannot erase a recorded success. It appears as a problem instead.
            WHEN r.result='succeeded' AND r.accepted_at<=r.authorized_at AND r.authorized_at<=r.resolved_at
                 AND r.resolved_at<=instant THEN 'succeeded'
            WHEN 'failed'=ANY(r.stops) THEN 'failed'
            ELSE 'pending' END AS state,
            'dispute'=ANY(r.stops) OR 'dispute_observed'=ANY(r.observed) AS disputed,
            'other_refund'=ANY(r.stops) OR 'refund_observed'=ANY(r.observed) OR r.refunded_elsewhere AS other_refund
        FROM records AS r
    ), named AS (
        SELECT s.*,array_remove(ARRAY[
            CASE WHEN 'conflict'=ANY(s.stops) OR (NOT (s.disputed OR s.other_refund OR s.paid_elsewhere)
                AND (NOT s.clear OR s.accepted_at>instant OR (s.state='pending' AND (s.result IS NOT NULL OR s.authorized_at>instant))))
                THEN 'conflict' END,
            CASE WHEN s.disputed THEN 'dispute' END,
            -- A later record may cover this. Only a failure of the automatic refund makes it disappear.
            CASE WHEN s.state='succeeded' AND s.paid_by_hand AND NOT 'failed'=ANY(s.stops) THEN 'duplicate' END,
            CASE WHEN 'failed'=ANY(s.stops) THEN 'failed' END,
            CASE WHEN s.paid_elsewhere THEN 'other_payment' END,
            CASE WHEN s.other_refund THEN 'other_refund' END],NULL) AS found
        FROM states AS s
    )
    -- Count from the only permit, because a refund that was just sent can still arrive.
    -- Alongside another problem the delay is no news and would only reopen a resolution.
    SELECT n.state,CASE WHEN cardinality(n.found)=0 AND n.state='pending'
               AND greatest(n.accepted_at,n.authorized_at)<=instant-interval '24 hours' THEN ARRAY['delayed'] ELSE n.found END,
           CASE WHEN n.state='succeeded' THEN n.resolved_at END,n.paid_at
    FROM named AS n;
$status$;
REVOKE ALL ON FUNCTION customer_cancellation.refund_status(uuid,uuid,timestamptz) FROM PUBLIC;

-- Whether a resolution still stands for everything that is known now.
CREATE OR REPLACE FUNCTION customer_cancellation.resolution_covers(outcome text, included text[], found text[])
RETURNS boolean LANGUAGE sql IMMUTABLE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp AS $covers$
    -- The lookup may find the very refund that the person stated.
    SELECT coalesce(outcome<>'reopened' AND found<@(included || CASE WHEN outcome='refunded_in_stripe'
        THEN ARRAY['other_refund'] ELSE ARRAY[]::text[] END),false);
$covers$;
REVOKE ALL ON FUNCTION customer_cancellation.resolution_covers(text,text[],text[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION customer_cancellation.facility_refunds(
    requested uuid, staff uuid, proof bytea, only_attention boolean,
    after_accepted timestamptz, after_booking uuid, page_size integer
)
RETURNS TABLE (
    booking_id uuid, accepted_at timestamptz, by_facility boolean, first_use timestamptz, currency text,
    total_minor bigint, refund_minor bigint, refund_state text, attention text, resolved_at timestamptz,
    paid_at timestamptz, problems text[], revision integer, outcome text, recorded_at timestamptz,
    recorded_by uuid, recorded_name text, covered boolean, seats text
)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $refunds$
BEGIN
    IF page_size IS NULL OR page_size NOT BETWEEN 1 AND 51 OR only_attention IS NULL
       OR (after_accepted IS NULL)<>(after_booking IS NULL) THEN
        RAISE invalid_parameter_value USING MESSAGE='Invalid refund page';
    END IF;
    PERFORM customer_cancellation.lock_scope(requested);
    IF NOT customer_cancellation.staff_allows(requested,staff,proof,false,clock_timestamp()) THEN
        RAISE no_data_found USING MESSAGE='Facility unavailable';
    END IF;

    RETURN QUERY
    -- Read the clock after this statement took its snapshot. An earlier time would
    -- turn a refund that was recorded in between into a contradiction.
    WITH clock AS MATERIALIZED (
        SELECT clock_timestamp() AS instant
    ), candidates AS MATERIALIZED (
        SELECT c.reservation_id,c.hold_id,c.accepted_at,c.decided_by,c.first_use_at,c.currency,c.total_minor,c.refund_minor
        FROM public.reservation_cancellations AS c
        WHERE c.facility_id=customer_cancellation.require_facility(requested)
          AND (after_booking IS NULL OR (c.accepted_at,c.reservation_id)<(after_accepted,after_booking))
        ORDER BY c.accepted_at DESC,c.reservation_id DESC
        -- Whether a booking needs attention is known only after reading all of its records.
        LIMIT CASE WHEN only_attention THEN NULL ELSE page_size END
    ), reasons AS (
        SELECT c.*,s.refund_state AS state,s.problems AS found,s.resolved_at AS settled_at,s.paid_at AS payment_at,
               CASE WHEN 'failed'=ANY(s.problems) THEN 'failed'
                    WHEN 'dispute'=ANY(s.problems) THEN 'dispute'
                    WHEN 'delayed'=ANY(s.problems) THEN 'delayed'
                    WHEN cardinality(s.problems)>0 THEN 'needs_review' END AS reason
        FROM candidates AS c CROSS JOIN clock AS t
        CROSS JOIN LATERAL customer_cancellation.refund_status(requested,c.reservation_id,t.instant) AS s
    ), resolved AS (
        SELECT r.*,l.number,l.outcome AS latest,l.recorded_at AS latest_at,l.recorded_by AS latest_by,
               customer_cancellation.resolution_covers(l.outcome,l.problems,r.found) AS complete
        FROM reasons AS r
        LEFT JOIN LATERAL (
            SELECT x.number,x.outcome,x.problems,x.recorded_at,x.recorded_by
            FROM public.cancellation_refund_resolutions AS x
            WHERE x.facility_id=requested AND x.reservation_id=r.reservation_id
            ORDER BY x.number DESC LIMIT 1
        ) AS l ON true
    ), page AS MATERIALIZED (
        SELECT * FROM resolved AS r WHERE NOT only_attention OR (r.reason IS NOT NULL AND NOT r.complete)
        ORDER BY r.accepted_at DESC,r.reservation_id DESC LIMIT page_size
    )
    SELECT s.reservation_id,s.accepted_at,s.decided_by IS NOT NULL,s.first_use_at,s.currency,s.total_minor,s.refund_minor,
           s.state,s.reason,s.settled_at,s.payment_at,s.found,coalesce(s.number,0),s.latest,s.latest_at,s.latest_by,n.name,s.complete,
           CASE WHEN NOT EXISTS (
               SELECT FROM public.inventory_hold_claims AS hc
               JOIN public.inventory_claims AS i ON i.facility_id=hc.facility_id AND i.id=hc.claim_id
               WHERE hc.facility_id=requested AND hc.hold_id=s.hold_id AND i.released_at IS NULL
           ) THEN 'released' WHEN EXISTS (
               SELECT FROM public.cancellation_release_decisions AS d
               WHERE d.facility_id=requested AND d.reservation_id=s.reservation_id
           ) THEN 'releasing' ELSE 'held' END
    FROM page AS s
    LEFT JOIN public.facility_staff_names AS n ON n.facility_id=requested AND n.user_id=s.latest_by
    ORDER BY s.accepted_at DESC,s.reservation_id DESC;

    -- RETURN QUERY buffers rows. Only an exception can discard them all.
    PERFORM customer_cancellation.require_facility(requested);
    IF NOT customer_cancellation.staff_allows(requested,staff,proof,false,clock_timestamp()) THEN
        RAISE no_data_found USING MESSAGE='Facility unavailable';
    END IF;
END;
$refunds$;
REVOKE ALL ON FUNCTION customer_cancellation.facility_refunds(uuid,uuid,bytea,boolean,timestamptz,uuid,integer) FROM PUBLIC;

-- Records a statement by an owner or manager. While it stands, no automatic
-- refund gets a permit. No row means that the person may not decide or that
-- something changed.
CREATE OR REPLACE FUNCTION customer_cancellation.facility_resolve_refund(
    requested uuid, booking uuid, staff uuid, proof bytea, seen_revision integer, seen_problems text[], decision text
)
RETURNS TABLE (revision integer, recorded_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $resolve$
DECLARE
    customer uuid;
    known text[];
    state text;
    latest record;
BEGIN
    PERFORM customer_cancellation.lock_scope(requested);
    IF seen_revision IS NULL OR seen_revision NOT BETWEEN 0 AND 999 OR seen_problems IS NULL OR decision IS NULL
       OR decision NOT IN ('refunded_in_stripe','refunded_otherwise','not_needed','reopened')
       OR NOT customer_cancellation.staff_allows(requested,staff,proof,true,clock_timestamp()) THEN RETURN; END IF;
    SELECT c.user_id INTO customer FROM public.reservation_cancellations AS c
    WHERE c.facility_id=requested AND c.reservation_id=booking;
    IF NOT FOUND THEN RETURN; END IF;
    -- The permit for the automatic refund takes the same locks. Whichever comes second sees the other one.
    IF NOT customer_cancellation.lock_booking(requested,booking,customer)
       OR NOT customer_cancellation.lock_staff(requested,staff,proof) THEN RETURN; END IF;

    SELECT s.problems,s.refund_state INTO known,state
    FROM customer_cancellation.refund_status(customer_cancellation.require_facility(requested),booking,clock_timestamp()) AS s;
    IF NOT FOUND OR known IS DISTINCT FROM ARRAY(SELECT p FROM unnest(seen_problems) AS p ORDER BY p COLLATE "C") THEN RETURN; END IF;
    SELECT x.number,x.outcome INTO latest FROM public.cancellation_refund_resolutions AS x
    WHERE x.facility_id=requested AND x.reservation_id=booking ORDER BY x.number DESC LIMIT 1;
    IF coalesce(latest.number,0)<>seen_revision
       OR (decision='reopened' AND coalesce(latest.outcome,'reopened')='reopened')
       -- Without a problem the automatic refund is still on its way or has arrived. A person can
       -- then only take back a record or admit that they paid as well.
       OR (cardinality(known)=0 AND decision<>'reopened' AND NOT (decision='refunded_otherwise' AND state='succeeded'))
       OR NOT customer_cancellation.staff_allows(requested,staff,proof,true,clock_timestamp()) THEN RETURN; END IF;

    BEGIN
        -- Two people who saw the same number cannot both add the next one.
        INSERT INTO public.cancellation_refund_resolutions AS x(
            facility_id,reservation_id,number,outcome,problems,recorded_by,recorded_at
        ) VALUES (requested,booking,seen_revision+1,decision,known,staff,clock_timestamp())
        ON CONFLICT DO NOTHING RETURNING x.number,x.recorded_at INTO revision,recorded_at;
        IF NOT FOUND THEN RETURN; END IF;
        PERFORM customer_cancellation.require_facility(requested);
        IF NOT customer_cancellation.staff_allows(requested,staff,proof,true,clock_timestamp()) THEN
            RAISE SQLSTATE 'P0190' USING MESSAGE='Access ended';
        END IF;
    EXCEPTION WHEN SQLSTATE 'P0190' THEN
        RETURN;
    END;
    RETURN NEXT;
END;
$resolve$;
REVOKE ALL ON FUNCTION customer_cancellation.facility_resolve_refund(uuid,uuid,uuid,bytea,integer,text[],text) FROM PUBLIC;

-- Decides only. The release login finds the decision and frees the seats.
-- No row means that the person may not decide or that something changed.
CREATE OR REPLACE FUNCTION customer_cancellation.facility_release_seats(
    requested uuid, booking uuid, staff uuid, proof bytea, seen_revision integer
)
RETURNS TABLE (decided_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $seats$
DECLARE
    target record;
    latest record;
BEGIN
    PERFORM customer_cancellation.lock_scope(requested);
    IF seen_revision IS NULL OR NOT customer_cancellation.staff_allows(requested,staff,proof,true,clock_timestamp()) THEN RETURN; END IF;
    SELECT c.user_id,c.request_id,c.hold_id INTO target FROM public.reservation_cancellations AS c
    WHERE c.facility_id=requested AND c.reservation_id=booking;
    IF NOT FOUND THEN RETURN; END IF;
    IF NOT customer_cancellation.lock_booking(requested,booking,target.user_id)
       OR NOT customer_cancellation.lock_staff(requested,staff,proof) THEN RETURN; END IF;

    SELECT l.number,customer_cancellation.resolution_covers(l.outcome,l.problems,s.problems) AS covered,
           -- Nothing is left to pay, so only a changed allocation can have kept the seats.
           cardinality(s.problems)=0 AND s.refund_state IN ('not_required','succeeded') AS settled INTO latest
    FROM customer_cancellation.refund_status(customer_cancellation.require_facility(requested),booking,clock_timestamp()) AS s
    LEFT JOIN LATERAL (
        SELECT x.number,x.outcome,x.problems FROM public.cancellation_refund_resolutions AS x
        WHERE x.facility_id=requested AND x.reservation_id=booking ORDER BY x.number DESC LIMIT 1
    ) AS l ON true;
    IF NOT FOUND OR coalesce(latest.number,0)<>seen_revision OR NOT (latest.covered OR latest.settled) OR NOT EXISTS (
        SELECT FROM public.inventory_hold_claims AS hc
        JOIN public.inventory_claims AS i ON i.facility_id=hc.facility_id AND i.id=hc.claim_id
        WHERE hc.facility_id=requested AND hc.hold_id=target.hold_id AND i.released_at IS NULL
    ) OR NOT customer_cancellation.staff_allows(requested,staff,proof,true,clock_timestamp()) THEN RETURN; END IF;

    BEGIN
        decided_at := clock_timestamp();
        INSERT INTO public.cancellation_release_decisions AS x(
            facility_id,reservation_id,request_id,hold_id,resolution,decided_by,decided_at
        ) VALUES (requested,booking,target.request_id,target.hold_id,latest.number,staff,facility_release_seats.decided_at)
        ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN RETURN; END IF;
        PERFORM customer_cancellation.require_facility(requested);
        IF NOT customer_cancellation.staff_allows(requested,staff,proof,true,clock_timestamp()) THEN
            RAISE SQLSTATE 'P0190' USING MESSAGE='Access ended';
        END IF;
    EXCEPTION WHEN SQLSTATE 'P0190' THEN
        RETURN;
    END;
    RETURN NEXT;
END;
$seats$;
REVOKE ALL ON FUNCTION customer_cancellation.facility_release_seats(uuid,uuid,uuid,bytea,integer) FROM PUBLIC;
