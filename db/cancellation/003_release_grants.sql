-- Only released_at is written by the release owner. The other column
-- UPDATE permissions are needed by lock_booking and the scope and target locks.
GRANT USAGE ON SCHEMA public, cancellation_release, customer_cancellation, checkout_confirmation TO sauna_release_owner;
GRANT SELECT (role_oid,role_name,facility_id,enabled), UPDATE (role_oid)
    ON public.cancellation_release_roles TO sauna_release_owner;
GRANT SELECT (id), UPDATE (id) ON public.facilities TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,id,user_id,quote_id,state,created_at,expires_at), UPDATE (id)
    ON public.inventory_holds TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,id,user_id,status,currency,total_minor,created_at), UPDATE (id)
    ON public.reservations TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,user_id,hold_id,reservation_status,payment_status), UPDATE (reservation_id)
    ON public.reservation_holds TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,user_id,reservation_status,state,payment_id,currency,
              total_minor,created_at,expires_at,paid_at), UPDATE (reservation_id)
    ON public.checkout_attempts TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,id,user_id,currency,total_minor,issued_at,expires_at), UPDATE (id)
    ON public.cart_quotes TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,quote_id,position,product_id,kind,starts_at,ends_at,people,tents,
              unit_price_minor,units,total_minor), UPDATE (position)
    ON public.cart_quote_items TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,id,reservation_id,product_id,quantity,unit_price_minor,starts_at,ends_at), UPDATE (id)
    ON public.reservation_items TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,position,item_id), UPDATE (position)
    ON public.reservation_item_positions TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,hold_id,quote_id,position,claim_id), UPDATE (claim_id)
    ON public.inventory_hold_claims TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,
              seat_slots,created_at,released_at)
    ON public.inventory_claims TO sauna_release_owner,sauna_dispatch_owner;
GRANT UPDATE (released_at) ON public.inventory_claims TO sauna_release_owner;
GRANT UPDATE (id) ON public.inventory_claims TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,paid,payment_id)
    ON public.checkout_event_receipts TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,kind,payment_id,currency,total_minor,created_at,expires_at,paid_at,recorded_at)
    ON public.checkout_confirmation_history TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id)
    ON public.checkout_refund_evidence, public.checkout_refund_history TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,user_id,reservation_created_at,policy_effective_at,customer_rule,closure_rule)
    ON public.reservation_cancellation_terms TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,effective_at,customer_rule,closure_rule)
    ON public.facility_cancellation_policies TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,request_id,user_id,hold_id,payment_id,currency,total_minor,
              reservation_created_at,checkout_created_at,hold_expires_at,confirmed_at,policy_effective_at,
              customer_rule,first_item_id,first_use_at,accepted_at,fee_minor,refund_minor,decided_by)
    ON public.reservation_cancellations TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,request_id,hold_id,quote_id,position,item_id,claim_id,product_id,
              product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots,claim_created_at,
              people,tents,unit_price_minor,quantity,total_minor)
    ON public.cancellation_claim_snapshots TO sauna_release_owner,sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,request_id,refund_minor,accepted_at,refund_key,started_at)
    ON public.cancellation_refund_starts TO sauna_release_owner;
GRANT SELECT (facility_id,reservation_id,request_id,refund_key,started_at,refund_minor,payment_id,currency,
              checkout_created_at,expires_at,paid_at), UPDATE (reservation_id)
    ON public.cancellation_refund_targets TO sauna_release_owner;
GRANT SELECT (facility_id,reservation_id,request_id,refund_key,started_at,authorized_at)
    ON public.cancellation_refund_dispatches TO sauna_release_owner;
GRANT SELECT (facility_id,reservation_id) ON public.cancellation_refund_stops TO sauna_release_owner;
GRANT SELECT (facility_id,reservation_id,request_id,payment_id,expires_at,paid_at,refund_id)
    ON public.refund_bindings TO sauna_release_owner;
GRANT SELECT (facility_id,reservation_id,request_id,refund_minor,accepted_at,result,resolved_at,refund_key,started_at,refund_id),
      INSERT (facility_id,reservation_id,request_id,refund_minor,accepted_at,result,resolved_at)
    ON public.cancellation_refund_results TO sauna_release_owner;
GRANT SELECT (facility_id,reservation_id,request_id,hold_id,resolved_at,released_at),
      INSERT (facility_id,reservation_id,request_id,hold_id,resolved_at,released_at)
    ON public.cancellation_inventory_releases TO sauna_release_owner;
GRANT SELECT (facility_id,reservation_id,request_id,hold_id,decided_at)
    ON public.cancellation_release_decisions TO sauna_release_owner;
GRANT SELECT (facility_id,reservation_id,decided_at,released_at),
      INSERT (facility_id,reservation_id,decided_at,released_at)
    ON public.cancellation_decided_releases TO sauna_release_owner;
