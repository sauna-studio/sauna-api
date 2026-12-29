-- What current staff may know about the refunds of accepted cancellations.
-- Changes nothing and leaves out every person and payment identifier.
CREATE OR REPLACE FUNCTION customer_cancellation.facility_refunds(
    requested uuid, staff uuid, proof bytea, only_attention boolean,
    after_accepted timestamptz, after_booking uuid, page_size integer
)
RETURNS TABLE (
    booking_id uuid, accepted_at timestamptz, by_facility boolean, first_use timestamptz, currency text,
    total_minor bigint, refund_minor bigint, refund_state text, attention text, resolved_at timestamptz,
    paid_at timestamptz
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
        SELECT c.reservation_id,c.request_id,c.accepted_at,c.decided_by,c.first_use_at,c.currency,
               c.total_minor,c.refund_minor
        FROM public.reservation_cancellations AS c
        WHERE c.facility_id=customer_cancellation.require_facility(requested)
          AND (after_booking IS NULL OR (c.accepted_at,c.reservation_id)<(after_accepted,after_booking))
        ORDER BY c.accepted_at DESC,c.reservation_id DESC
        -- Whether a booking needs attention is known only after reading all of its records.
        LIMIT CASE WHEN only_attention THEN NULL ELSE page_size END
    ), records AS (
        SELECT c.*,t.instant,z.result,z.resolved_at,d.authorized_at,p.paid_at,
               customer_cancellation.payment_clear(requested,c.reservation_id,a.payment_id,d.authorized_at IS NOT NULL)
                   IS TRUE AS clear,
               EXISTS (SELECT FROM public.cancellation_refund_stops AS x
                       WHERE x.facility_id=requested AND x.reservation_id=c.reservation_id) AS stopped,
               EXISTS (SELECT FROM public.cancellation_refund_stops AS x
                       WHERE x.facility_id=requested AND x.reservation_id=c.reservation_id AND x.reason='failed') AS failed,
               EXISTS (SELECT FROM public.cancellation_refund_stops AS x
                       WHERE x.facility_id=requested AND x.reservation_id=c.reservation_id AND x.reason='dispute')
                   OR EXISTS (SELECT FROM public.checkout_confirmation_history AS h
                              WHERE h.facility_id=requested AND h.reservation_id=c.reservation_id
                                AND h.kind='dispute_observed') AS disputed
        FROM candidates AS c CROSS JOIN clock AS t
        -- An acceptance always refers to this one confirmation.
        JOIN public.checkout_confirmation_history AS p ON p.facility_id=requested
          AND p.reservation_id=c.reservation_id AND p.kind='confirmed'
        LEFT JOIN public.checkout_attempts AS a ON a.facility_id=requested AND a.reservation_id=c.reservation_id
        LEFT JOIN public.cancellation_refund_dispatches AS d ON d.facility_id=requested
          AND d.reservation_id=c.reservation_id AND d.request_id=c.request_id
        LEFT JOIN public.cancellation_refund_results AS z ON z.facility_id=requested
          AND z.reservation_id=c.reservation_id AND z.request_id=c.request_id
    ), states AS (
        SELECT r.*,CASE
            WHEN r.refund_minor=0 THEN 'not_required'
            -- A later stop cannot erase a recorded success. It appears as attention instead.
            WHEN r.result='succeeded' AND r.accepted_at<=r.authorized_at AND r.authorized_at<=r.resolved_at
                 AND r.resolved_at<=r.instant THEN 'succeeded'
            WHEN r.failed THEN 'failed'
            ELSE 'pending' END AS state
        FROM records AS r
    ), reasons AS (
        SELECT s.*,CASE
            WHEN s.failed THEN 'failed'
            WHEN s.disputed THEN 'dispute'
            WHEN s.stopped OR NOT s.clear OR s.accepted_at>s.instant
                 OR (s.state='pending' AND (s.result IS NOT NULL OR s.authorized_at>s.instant)) THEN 'needs_review'
            WHEN s.state='pending' AND s.accepted_at<=s.instant-interval '24 hours' THEN 'delayed' END AS reason
        FROM states AS s
    )
    SELECT s.reservation_id,s.accepted_at,s.decided_by IS NOT NULL,s.first_use_at,s.currency,s.total_minor,s.refund_minor,
           s.state,s.reason,CASE WHEN s.state='succeeded' THEN s.resolved_at END,s.paid_at
    FROM reasons AS s
    WHERE NOT only_attention OR s.reason IS NOT NULL
    ORDER BY s.accepted_at DESC,s.reservation_id DESC LIMIT page_size;

    -- RETURN QUERY buffers rows. Only an exception can discard them all.
    PERFORM customer_cancellation.require_facility(requested);
    IF NOT customer_cancellation.staff_allows(requested,staff,proof,false,clock_timestamp()) THEN
        RAISE no_data_found USING MESSAGE='Facility unavailable';
    END IF;
END;
$refunds$;
REVOKE ALL ON FUNCTION customer_cancellation.facility_refunds(uuid,uuid,bytea,boolean,timestamptz,uuid,integer) FROM PUBLIC;
