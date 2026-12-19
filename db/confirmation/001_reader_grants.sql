GRANT USAGE ON SCHEMA public, checkout_confirmation TO sauna_confirmation_owner;
GRANT SELECT (role_oid, role_name, facility_id, enabled)
    ON public.checkout_confirmation_roles TO sauna_confirmation_owner;
GRANT SELECT (facility_id, reservation_id, user_id, create_key, currency, total_minor,
              reservation_status, state, session_id, payment_id, created_at, expires_at, paid_at)
    ON public.checkout_attempts TO sauna_confirmation_owner;
GRANT SELECT (facility_id, reservation_id, event_id, event_type, paid, session_id, payment_id)
    ON public.checkout_event_receipts TO sauna_confirmation_owner;
GRANT SELECT (facility_id, reservation_id, hold_id, user_id, reservation_status, payment_status)
    ON public.reservation_holds TO sauna_confirmation_owner;
GRANT SELECT (facility_id, id, user_id, currency, total_minor, status, created_at)
    ON public.reservations TO sauna_confirmation_owner;
GRANT SELECT (facility_id, id, user_id, state, quote_id, created_at, expires_at)
    ON public.inventory_holds TO sauna_confirmation_owner;
GRANT SELECT (facility_id, id, user_id, currency, total_minor)
    ON public.cart_quotes TO sauna_confirmation_owner;
GRANT SELECT (facility_id, reservation_id)
    ON public.checkout_confirmation_history, public.checkout_refund_evidence, public.checkout_refund_history,
       public.cancellation_refund_dispatches
    TO sauna_confirmation_owner;
