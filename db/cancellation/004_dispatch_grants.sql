-- The shared settlement reads and row locks are in 003_release_grants.
-- The login can only execute the dispatch entry points.
GRANT USAGE ON SCHEMA public, cancellation_refund, customer_cancellation, checkout_confirmation TO sauna_dispatch_owner;
GRANT SELECT (role_oid,role_name,facility_id,enabled), UPDATE (role_oid)
    ON public.cancellation_refund_roles TO sauna_dispatch_owner;
GRANT SELECT (session_id,create_key) ON public.checkout_attempts TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,request_id,refund_minor,accepted_at,refund_key,started_at),
    INSERT (facility_id,reservation_id,request_id,refund_minor,accepted_at,refund_key,started_at),
    UPDATE (reservation_id) ON public.cancellation_refund_starts TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,request_id,refund_key,started_at,create_key,session_id,payment_id,
              currency,refund_minor,checkout_created_at,expires_at,paid_at),
    INSERT (facility_id,reservation_id,request_id,refund_key,started_at,create_key,session_id,payment_id,
            currency,refund_minor,checkout_created_at,expires_at,paid_at),
    UPDATE (reservation_id) ON public.cancellation_refund_targets TO sauna_dispatch_owner;
GRANT INSERT (facility_id,reservation_id,kind,charge_digest) ON public.checkout_refund_evidence TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,request_id,refund_key,started_at,charge_digest,authorized_at),
    INSERT (facility_id,reservation_id,request_id,refund_key,started_at,charge_digest,authorized_at)
    ON public.cancellation_refund_dispatches TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,reason),
    INSERT (facility_id,reservation_id,request_id,refund_key,started_at,reason)
    ON public.cancellation_refund_stops TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id) ON public.cancellation_inventory_releases TO sauna_dispatch_owner;
GRANT SELECT (refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,request_id),
    INSERT (refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,request_id)
    ON public.refund_bindings TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,request_id,refund_minor,result,refund_key,started_at,refund_id,resolved_at),
    INSERT (facility_id,reservation_id,request_id,refund_minor,accepted_at,result,refund_key,started_at,refund_id,resolved_at)
    ON public.cancellation_refund_results TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,number,outcome) ON public.cancellation_refund_resolutions TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id) ON public.cancellation_release_decisions TO sauna_dispatch_owner;
GRANT SELECT (facility_id,reservation_id,checked_at), INSERT (facility_id,reservation_id,checked_at),
    UPDATE (checked_at) ON public.cancellation_refund_checks TO sauna_dispatch_owner;
