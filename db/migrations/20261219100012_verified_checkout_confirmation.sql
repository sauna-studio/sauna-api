-- Modify "checkout_attempts" table
ALTER TABLE "checkout_attempts" DROP CONSTRAINT "checkout_release_valid", ADD CONSTRAINT "checkout_release_valid" CHECK ((reservation_status = 'pending_payment'::text) OR ((reservation_status = 'confirmed'::text) AND (state = 'paid_on_time'::text)) OR ((reservation_status = 'expired'::text) AND (state = ANY (ARRAY['expired'::text, 'refunded'::text]))));
