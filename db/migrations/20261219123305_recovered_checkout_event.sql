-- Modify "checkout_event_receipts" table
ALTER TABLE "checkout_event_receipts" ADD CONSTRAINT "checkout_recovery_paid" CHECK ((NOT recovered) OR paid), ADD COLUMN "recovered" boolean NOT NULL DEFAULT false;
