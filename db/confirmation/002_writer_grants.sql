-- The grants for the two public functions extend 001_reader_grants.sql.
-- Row locks require UPDATE on at least one column of each locked table.
GRANT SELECT (id), UPDATE (id) ON public.facilities TO sauna_confirmation_owner;
GRANT UPDATE (role_oid) ON public.checkout_confirmation_roles TO sauna_confirmation_owner;
GRANT UPDATE (state) ON public.inventory_holds TO sauna_confirmation_owner;
GRANT UPDATE (status) ON public.reservations TO sauna_confirmation_owner;
GRANT UPDATE (payment_status) ON public.reservation_holds TO sauna_confirmation_owner;
GRANT UPDATE (reservation_id) ON public.checkout_attempts TO sauna_confirmation_owner;
GRANT SELECT (issued_at, expires_at), UPDATE (id) ON public.cart_quotes TO sauna_confirmation_owner;
GRANT SELECT (facility_id, quote_id, position, product_id, kind, starts_at, ends_at, people, tents,
              unit_price_minor, units, total_minor), UPDATE (position)
    ON public.cart_quote_items TO sauna_confirmation_owner;
GRANT SELECT (facility_id, id, reservation_id, product_id, quantity, unit_price_minor, starts_at, ends_at),
      UPDATE (id) ON public.reservation_items TO sauna_confirmation_owner;
GRANT SELECT (facility_id, reservation_id, position, item_id), UPDATE (position)
    ON public.reservation_item_positions TO sauna_confirmation_owner;
GRANT SELECT (facility_id, hold_id, quote_id, position, claim_id), UPDATE (claim_id)
    ON public.inventory_hold_claims TO sauna_confirmation_owner;
GRANT SELECT (facility_id, id, product_id, product_kind, starts_at, ends_at, released_at), UPDATE (id)
    ON public.inventory_claims TO sauna_confirmation_owner;
GRANT SELECT (kind),
      INSERT (facility_id, reservation_id, kind, event_id, session_id, payment_id, currency, total_minor,
              created_at, expires_at, paid_at, reservation_status)
    ON public.checkout_confirmation_history TO sauna_confirmation_owner;
