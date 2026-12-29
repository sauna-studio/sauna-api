-- Modify "reservation_cancellations" table
ALTER TABLE "reservation_cancellations" DROP CONSTRAINT "cancellation_price_valid", ADD CONSTRAINT "cancellation_price_valid" CHECK ((total_minor > 0) AND
CASE
    WHEN ((decided_by IS NOT NULL) OR (customer_rule = 'before_start'::text) OR ((first_use_at - accepted_at) >= '24:00:00'::interval)) THEN ((fee_minor = 0) AND (refund_minor = total_minor))
    ELSE ((fee_minor = total_minor) AND (refund_minor = 0))
END), ADD CONSTRAINT "cancellation_decision_valid" CHECK (((decided_by IS NULL) = (closure_reason IS NULL)) AND ((decided_by IS NULL) OR (decided_by <> user_id)) AND ((closure_reason IS NULL) OR (closure_reason = ANY (ARRAY['maintenance'::text, 'flood'::text, 'weather'::text, 'other'::text])))), ADD COLUMN "decided_by" uuid NULL, ADD COLUMN "closure_reason" text NULL, ADD CONSTRAINT "reservation_cancellations_decided_by_fkey" FOREIGN KEY ("decided_by") REFERENCES "users" ("id") ON UPDATE NO ACTION ON DELETE NO ACTION;
