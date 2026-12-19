-- This is a historical lookup. A success remains visible even if a
-- later observation blocks automated release. Neither field authorizes it.
CREATE OR REPLACE FUNCTION cancellation_refund.receipt(
    requested uuid, booking uuid, application uuid, expected_key uuid
)
RETURNS TABLE (refund_id text, resolved_us bigint, stopped boolean)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $receipt$
BEGIN
    PERFORM cancellation_refund.lock_scope(requested);
    PERFORM cancellation_refund.lock_start(requested,booking,application);
    RETURN QUERY
    SELECT b.refund_id,
           CASE WHEN r.resolved_at>=d.authorized_at THEN (extract(epoch FROM r.resolved_at)*1000000)::bigint END,
           EXISTS (SELECT FROM public.cancellation_refund_stops s
                   WHERE s.facility_id=requested AND s.reservation_id=booking)
           OR NOT customer_cancellation.payment_clear(requested,booking,t.payment_id,true)
           OR (r.resolved_at IS NOT NULL AND r.resolved_at<d.authorized_at)
    FROM public.cancellation_refund_targets t
    JOIN public.cancellation_refund_dispatches d
      USING (facility_id,reservation_id,request_id,refund_key,started_at)
    LEFT JOIN public.refund_bindings b ON b.facility_id=t.facility_id AND b.reservation_id=t.reservation_id
      AND b.request_id=t.request_id AND b.payment_id=t.payment_id AND b.paid_at=t.paid_at AND b.expires_at=t.expires_at
    LEFT JOIN public.cancellation_refund_results r ON r.facility_id=t.facility_id AND r.reservation_id=t.reservation_id
      AND r.request_id=t.request_id AND r.refund_minor=t.refund_minor AND r.result='succeeded'
      AND r.refund_key=t.refund_key AND r.started_at=t.started_at AND r.refund_id=b.refund_id
    WHERE t.facility_id=cancellation_refund.require_facility(requested) AND t.reservation_id=booking
      AND t.request_id=application AND t.refund_key=expected_key;
END;
$receipt$;
REVOKE ALL ON FUNCTION cancellation_refund.receipt(uuid,uuid,uuid,uuid) FROM PUBLIC;

-- Only a verified observation from the facility's dispatch worker may
-- supply an external ID. A timeout or an empty lookup is not a failure.
CREATE OR REPLACE FUNCTION cancellation_refund.record_verified(
    requested uuid, booking uuid, application uuid, expected_key uuid, expected_payment text,
    digest bytea, expected_currency text, expected_refund bigint, observed_id text, observation text
)
RETURNS text LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $record$
DECLARE
    locked boolean;
    target record;
    previous record;
    reason text;
    instant timestamptz;
BEGIN
    locked := cancellation_refund.lock_request(requested,booking,application);
    IF NOT locked THEN
        PERFORM cancellation_refund.lock_start(requested,booking,application);
    END IF;
    SELECT t.payment_id,t.currency,t.refund_minor,t.started_at,t.paid_at,t.expires_at,
           s.accepted_at,d.charge_digest,d.authorized_at INTO target
    FROM public.cancellation_refund_targets t
    JOIN public.cancellation_refund_dispatches d
      USING (facility_id,reservation_id,request_id,refund_key,started_at)
    JOIN public.cancellation_refund_starts s
      USING (facility_id,reservation_id,request_id,refund_key,started_at,refund_minor)
    WHERE t.facility_id=requested AND t.reservation_id=booking
      AND t.request_id=application AND t.refund_key=expected_key;
    IF NOT FOUND THEN RETURN NULL; END IF;

    IF observation IS NULL OR observation COLLATE "C" NOT IN ('pending','succeeded','failed')
       OR observed_id IS NULL OR octet_length(observed_id)>255
       OR observed_id COLLATE "C" !~ '^re_[a-zA-Z0-9_-]{1,252}$'
       OR target.payment_id COLLATE "C" IS DISTINCT FROM expected_payment
       OR target.currency COLLATE "C" IS DISTINCT FROM expected_currency
       OR target.refund_minor IS DISTINCT FROM expected_refund
       OR target.charge_digest IS DISTINCT FROM digest THEN
        reason := 'conflict';
    ELSE
        -- Match the late-payment writer. Read in a new statement after
        -- both the advisory wait and the unique-index conflict check.
        PERFORM pg_advisory_xact_lock(hashtextextended(observed_id,200));
        PERFORM cancellation_refund.require_facility(requested);
        INSERT INTO public.refund_bindings(
            refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,request_id
        ) VALUES (observed_id,requested,booking,target.payment_id,target.paid_at,target.expires_at,application)
        ON CONFLICT DO NOTHING;
        SELECT * INTO previous FROM cancellation_refund.receipt(requested,booking,application,expected_key);
        IF NOT FOUND OR previous.refund_id COLLATE "C" IS DISTINCT FROM observed_id THEN
            reason := 'conflict';
        ELSIF observation='failed' THEN
            reason := 'failed';
        ELSIF previous.stopped THEN
            RETURN 'stopped';
        ELSIF previous.resolved_us IS NOT NULL THEN
            RETURN 'succeeded';
        ELSIF NOT locked OR NOT EXISTS (SELECT FROM cancellation_refund.eligible(requested,booking,application,true)) THEN
            reason := 'conflict';
        ELSIF observation='pending' THEN
            RETURN 'pending';
        ELSE
            instant := clock_timestamp();
            IF instant>=target.authorized_at THEN
                INSERT INTO public.cancellation_refund_results(
                    facility_id,reservation_id,request_id,refund_minor,accepted_at,result,
                    refund_key,started_at,refund_id,resolved_at
                ) VALUES (requested,booking,application,target.refund_minor,target.accepted_at,'succeeded',
                          expected_key,target.started_at,observed_id,instant);
                IF NOT FOUND THEN RAISE EXCEPTION 'Missing refund result'; END IF;
                PERFORM cancellation_refund.require_facility(requested);
                RETURN 'succeeded';
            END IF;
            reason := 'conflict';
        END IF;
    END IF;
    IF NOT cancellation_refund.stop(requested,booking,application,expected_key,target.payment_id,reason) THEN
        RAISE EXCEPTION 'Missing refund stop';
    END IF;
    RETURN 'stopped';
END;
$record$;
REVOKE ALL ON FUNCTION cancellation_refund.record_verified(
    uuid,uuid,uuid,uuid,text,bytea,text,bigint,text,text
) FROM PUBLIC;
