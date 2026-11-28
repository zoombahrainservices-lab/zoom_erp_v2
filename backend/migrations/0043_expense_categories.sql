-- Named expense categories. A category does not choose the tax treatment,
-- the settlement, or the ledger account that posts. An optional account
-- mapping is stored for review and is not applied by posting.
-- Customer attribution is not the payee.

ALTER TABLE organizations
    ADD CONSTRAINT organizations_company_id_key UNIQUE (company_id, id);

ALTER TABLE accounting_accounts
    ADD CONSTRAINT accounting_accounts_company_id_key UNIQUE (company_id, id);

CREATE TABLE expense_categories (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    name text NOT NULL,
    active boolean NOT NULL DEFAULT true,
    default_account_id uuid,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT expense_categories_company_id_key UNIQUE (company_id, id),
    CONSTRAINT expense_categories_name_check CHECK (char_length(btrim(name)) BETWEEN 1 AND 80),
    CONSTRAINT expense_categories_account_fkey
        FOREIGN KEY (company_id, default_account_id)
        REFERENCES accounting_accounts (company_id, id)
);

CREATE UNIQUE INDEX expense_categories_name_key
    ON expense_categories (company_id, lower(btrim(name)));

ALTER TABLE direct_expenses
    ADD COLUMN category_id uuid,
    ADD COLUMN customer_organization_id uuid,
    ADD CONSTRAINT direct_expenses_category_fkey
        FOREIGN KEY (company_id, category_id)
        REFERENCES expense_categories (company_id, id),
    ADD CONSTRAINT direct_expenses_customer_fkey
        FOREIGN KEY (company_id, customer_organization_id)
        REFERENCES organizations (company_id, id);

CREATE INDEX direct_expenses_category_idx
    ON direct_expenses (company_id, category_id)
    WHERE category_id IS NOT NULL;

CREATE OR REPLACE FUNCTION seed_expense_categories(p_company uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO expense_categories (company_id, name)
    SELECT p_company, label.name
    FROM (
        VALUES
            ('Petty Expense'),
            ('GOSI'),
            ('Labour'),
            ('Other Expenses'),
            ('Vehicle Expense'),
            ('EWA'),
            ('EDAMA'),
            ('BIS')
    ) AS label(name)
    WHERE NOT EXISTS (
        SELECT 1 FROM expense_categories existing
        WHERE existing.company_id = p_company
          AND lower(btrim(existing.name)) = lower(btrim(label.name))
    );
END;
$$;

CREATE OR REPLACE FUNCTION seed_expense_categories_for_company() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM seed_expense_categories(NEW.id);
    RETURN NEW;
END;
$$;

CREATE TRIGGER companies_seed_expense_categories
    AFTER INSERT ON companies
    FOR EACH ROW
    EXECUTE FUNCTION seed_expense_categories_for_company();

SELECT seed_expense_categories(id) FROM companies;

REVOKE ALL ON TABLE expense_categories FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON expense_categories TO zoom_app;
REVOKE DELETE, TRUNCATE ON expense_categories FROM zoom_app;
