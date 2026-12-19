-- Exact microseconds avoid a Date round-trip changing the stored instant.
-- A different paid receipt for the same payment may observe the result;
-- it cannot replace the event that first established it.
CREATE OR REPLACE FUNCTION checkout_confirmation.outcome(
    requested uuid, booking uuid, expected_hold uuid, expected_quote uuid, expected_key uuid,
    expected_event text, expected_type text, expected_session text, expected_payment text,
    expected_currency text, expected_total bigint, created_us bigint, expires_us bigint, paid_us bigint
)
RETURNS TABLE (status text, refund_observed boolean, dispute_observed boolean)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $outcome$
BEGIN
    PERFORM checkout_confirmation.require_facility(requested);
    RETURN QUERY
    WITH history AS (
        SELECT count(*) FILTER (WHERE c.kind='confirmed')=1 AS confirmed,
               count(*) FILTER (WHERE c.kind='refund_observed')=1 AS refunded,
               count(*) FILTER (WHERE c.kind='dispute_observed')=1 AS disputed
        FROM public.checkout_confirmation_history AS c
        WHERE c.facility_id=requested AND c.reservation_id=booking
    )
    SELECT CASE
        WHEN r.currency<>a.currency OR r.total_minor<>a.total_minor
          OR q.currency<>a.currency OR q.total_minor<>a.total_minor OR h.expires_at<>a.expires_at
          OR h.created_at>r.created_at OR r.created_at>a.created_at
          OR h.created_at<date_trunc('second',q.issued_at) OR h.created_at>=q.expires_at
          OR h.state<>r.status OR l.reservation_status<>r.status OR a.reservation_status<>r.status
          -- Each protected dispatch references exactly one non-null charge
          -- on this booking. An extra observation must still stop confirmation.
          OR (SELECT count(*) FROM public.checkout_refund_evidence AS x
              WHERE x.facility_id=a.facility_id AND x.reservation_id=a.reservation_id)
             <> (SELECT count(*) FROM public.cancellation_refund_dispatches AS d
                 WHERE d.facility_id=a.facility_id AND d.reservation_id=a.reservation_id)
          OR EXISTS (SELECT FROM public.checkout_refund_history AS y
                     WHERE y.facility_id=a.facility_id AND y.reservation_id=a.reservation_id)
            THEN 'inconsistent'
        WHEN history.confirmed AND r.status='confirmed' AND l.payment_status='paid' THEN 'confirmed'
        WHEN NOT history.confirmed AND r.status='pending_payment' AND l.payment_status='not_started' THEN 'pending'
        ELSE 'inconsistent'
    END, history.refunded, history.disputed
    FROM public.checkout_attempts AS a
    JOIN public.checkout_event_receipts AS e
      ON e.facility_id=a.facility_id AND e.reservation_id=a.reservation_id
         AND e.session_id=a.session_id AND e.payment_id=a.payment_id AND e.paid
    JOIN public.reservation_holds AS l
      ON l.facility_id=a.facility_id AND l.reservation_id=a.reservation_id AND l.user_id=a.user_id
    JOIN public.reservations AS r
      ON r.facility_id=l.facility_id AND r.id=l.reservation_id AND r.user_id=l.user_id
    JOIN public.inventory_holds AS h
      ON h.facility_id=l.facility_id AND h.id=l.hold_id AND h.user_id=l.user_id
    JOIN public.cart_quotes AS q
      ON q.facility_id=h.facility_id AND q.id=h.quote_id AND q.user_id=h.user_id
    CROSS JOIN history
    WHERE a.facility_id=(SELECT checkout_confirmation.require_facility(requested))
      AND a.reservation_id=booking AND h.id=expected_hold AND q.id=expected_quote
      AND a.create_key=expected_key AND a.state='paid_on_time'
      AND e.event_id COLLATE "C"=expected_event AND e.event_type COLLATE "C"=expected_type
      AND a.session_id COLLATE "C"=expected_session AND a.payment_id COLLATE "C"=expected_payment
      AND a.currency COLLATE "C"=expected_currency AND a.total_minor=expected_total
      AND extract(epoch FROM a.created_at)*1000000=created_us
      AND extract(epoch FROM a.expires_at)*1000000=expires_us
      AND extract(epoch FROM a.paid_at)*1000000=paid_us
      AND a.created_at<=clock_timestamp()
      AND a.paid_at>=date_trunc('second',a.created_at)
      AND a.paid_at<=clock_timestamp() AND a.paid_at<a.expires_at;
END;
$outcome$;
REVOKE ALL ON FUNCTION checkout_confirmation.outcome(
    uuid,uuid,uuid,uuid,uuid,text,text,text,text,text,bigint,bigint,bigint,bigint
) FROM PUBLIC;
