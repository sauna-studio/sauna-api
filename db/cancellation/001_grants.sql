-- Only the NOLOGIN function owner needs the narrow UPDATE grants for row locks.
GRANT USAGE ON SCHEMA public, customer_cancellation, checkout_confirmation TO sauna_cancellation_owner;
GRANT SELECT (role_oid,role_name,facility_id,enabled), UPDATE (role_oid)
    ON public.cancellation_request_roles TO sauna_cancellation_owner;
GRANT SELECT (id), UPDATE (id) ON public.facilities TO sauna_cancellation_owner;
GRANT SELECT (token_hash,user_id,credential_id,origin,created_at,expires_at,revoked_at), UPDATE (revoked_at)
    ON public.auth_sessions TO sauna_cancellation_owner;
GRANT SELECT (id,user_id,created_at,revoked_at), UPDATE (revoked_at)
    ON public.passkey_credentials TO sauna_cancellation_owner;
GRANT SELECT (facility_id,id,user_id,quote_id,state,created_at,expires_at), UPDATE (id)
    ON public.inventory_holds TO sauna_cancellation_owner;
GRANT SELECT (facility_id,id,user_id,status,currency,total_minor,created_at), UPDATE (id)
    ON public.reservations TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,user_id,hold_id,reservation_status,payment_status), UPDATE (reservation_id)
    ON public.reservation_holds TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,user_id,reservation_status,state,payment_id,currency,
              total_minor,created_at,expires_at,paid_at,refund_started_at), UPDATE (reservation_id)
    ON public.checkout_attempts TO sauna_cancellation_owner;
GRANT SELECT (facility_id,id,user_id,currency,total_minor,issued_at,expires_at), UPDATE (id)
    ON public.cart_quotes TO sauna_cancellation_owner;
GRANT SELECT (facility_id,quote_id,position,product_id,kind,starts_at,ends_at,people,tents,
              unit_price_minor,units,total_minor), UPDATE (position)
    ON public.cart_quote_items TO sauna_cancellation_owner;
GRANT SELECT (facility_id,id,reservation_id,product_id,product_name_snapshot,quantity,unit_price_minor,starts_at,ends_at), UPDATE (id)
    ON public.reservation_items TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,position,item_id), UPDATE (position)
    ON public.reservation_item_positions TO sauna_cancellation_owner;
GRANT SELECT (facility_id,hold_id,quote_id,position,claim_id), UPDATE (claim_id)
    ON public.inventory_hold_claims TO sauna_cancellation_owner;
GRANT SELECT (facility_id,id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,
              seat_slots,created_at,released_at), UPDATE (id)
    ON public.inventory_claims TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,paid,payment_id)
    ON public.checkout_event_receipts TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,kind,payment_id,currency,total_minor,created_at,expires_at,paid_at,recorded_at)
    ON public.checkout_confirmation_history TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,kind) ON public.checkout_refund_evidence TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,previous_state,state) ON public.checkout_refund_history TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id) ON public.checkout_completion_observations TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,user_id,reservation_created_at,policy_effective_at,customer_rule,closure_rule)
    ON public.reservation_cancellation_terms TO sauna_cancellation_owner;
GRANT SELECT (facility_id,effective_at,customer_rule,closure_rule)
    ON public.facility_cancellation_policies TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,request_id,user_id,hold_id,currency,total_minor,fee_minor,refund_minor,accepted_at,
              first_use_at,decided_by,closure_reason),
      INSERT (facility_id,reservation_id,request_id,user_id,hold_id,payment_id,currency,total_minor,
              reservation_created_at,checkout_created_at,hold_expires_at,confirmed_at,policy_effective_at,
              customer_rule,first_item_id,first_use_at,accepted_at,fee_minor,refund_minor,decided_by,closure_reason)
    ON public.reservation_cancellations TO sauna_cancellation_owner;
GRANT SELECT (facility_id,user_id,role,status), UPDATE (created_at) ON public.facility_memberships TO sauna_cancellation_owner;
GRANT SELECT (facility_id,resource_id,starts_at,ends_at,released_at) ON public.inventory_blocks TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,request_id,hold_id,quote_id,position,item_id,claim_id,product_id,
              product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots,claim_created_at,
              people,tents,unit_price_minor,quantity,total_minor),
      INSERT (facility_id,reservation_id,request_id,hold_id,quote_id,position,item_id,claim_id,product_id,
              product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots,claim_created_at,
              people,tents,unit_price_minor,quantity,total_minor)
    ON public.cancellation_claim_snapshots TO sauna_cancellation_owner;

GRANT SELECT (facility_id,reservation_id,request_id,authorized_at) ON public.cancellation_refund_dispatches TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,request_id,result,resolved_at) ON public.cancellation_refund_results TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,reason) ON public.cancellation_refund_stops TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id,number,outcome,problems,recorded_by,recorded_at),
      INSERT (facility_id,reservation_id,number,outcome,problems,recorded_by,recorded_at)
    ON public.cancellation_refund_resolutions TO sauna_cancellation_owner;
GRANT SELECT (facility_id,user_id,name) ON public.facility_staff_names TO sauna_cancellation_owner;
GRANT SELECT (facility_id,reservation_id),
      INSERT (facility_id,reservation_id,request_id,hold_id,resolution,decided_by,decided_at)
    ON public.cancellation_release_decisions TO sauna_cancellation_owner;
