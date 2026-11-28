-- Optional customer credit limit assigned by a company administrator.
-- NULL means no credit limit was assigned. Existing parties stay without one.
-- This is not a ledger balance, an advance, or an unapplied credit note.
-- It does not restrict invoices, receipts, bills, or posting.

ALTER TABLE organizations
    ADD COLUMN credit_limit numeric;

ALTER TABLE organizations
    ADD CONSTRAINT organizations_credit_limit_nonnegative
    CHECK (credit_limit IS NULL OR credit_limit >= 0);
