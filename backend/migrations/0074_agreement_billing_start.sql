-- The lease can begin before Zoom starts drafting invoices. Periods before
-- the ERP billing date stay outside the draft schedule, including months
-- already invoiced by hand.

ALTER TABLE recurring_agreements
    ADD COLUMN agreement_start date;

UPDATE recurring_agreements
SET agreement_start = first_billing_date
WHERE agreement_start IS NULL;

ALTER TABLE recurring_agreements
    ALTER COLUMN agreement_start SET NOT NULL;

ALTER TABLE recurring_agreements
    ADD CONSTRAINT recurring_agreements_agreement_start_check
    CHECK (agreement_start <= first_billing_date);
