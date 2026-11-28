ALTER TABLE sales_invoices
    ADD COLUMN bank_account_id uuid;

ALTER TABLE sales_invoices
    ADD CONSTRAINT sales_invoices_bank_account_fkey
    FOREIGN KEY (bank_account_id) REFERENCES bank_accounts (id) ON DELETE SET NULL;
