-- Optional project defaults for a new cost. A blank default stays blank.
-- The category mapping is not a ledger account; posting still uses the line account.
-- A supplier bill may name an expense category without requiring one.

ALTER TABLE jobs
    ADD COLUMN default_activity_id uuid,
    ADD COLUMN default_expense_category_id uuid;

ALTER TABLE jobs
    ADD CONSTRAINT jobs_default_activity_fkey
        FOREIGN KEY (company_id, default_activity_id)
        REFERENCES business_activities (company_id, id),
    ADD CONSTRAINT jobs_default_category_fkey
        FOREIGN KEY (company_id, default_expense_category_id)
        REFERENCES expense_categories (company_id, id);

ALTER TABLE supplier_bills
    ADD COLUMN category_id uuid;

ALTER TABLE supplier_bills
    ADD CONSTRAINT supplier_bills_category_fkey
        FOREIGN KEY (company_id, category_id)
        REFERENCES expense_categories (company_id, id);
