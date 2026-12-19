-- Modify "cancellation_refund_results" table
ALTER TABLE "cancellation_refund_results" ADD CONSTRAINT "cancellation_refund_binding_fk" FOREIGN KEY ("facility_id", "reservation_id", "refund_id") REFERENCES "refund_bindings" ("facility_id", "reservation_id", "refund_id") ON UPDATE NO ACTION ON DELETE NO ACTION;
-- Modify "checkout_attempts" table
ALTER TABLE "checkout_attempts" ADD CONSTRAINT "checkout_refund_binding_fk" FOREIGN KEY ("facility_id", "reservation_id", "refund_id") REFERENCES "refund_bindings" ("facility_id", "reservation_id", "refund_id") ON UPDATE NO ACTION ON DELETE NO ACTION;
