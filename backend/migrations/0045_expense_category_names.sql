-- Additional expense category names from the category report.
-- Names are inserted once per company. Existing names are left unchanged.
-- "Other Exp" is not merged with "Other Expenses".
-- "Vehicle maintenance" is not merged with "Vehicle Expense".
-- "Allowances" already covers the ALLOWANCES row.
-- "Petty Expense" is already seeded and is not inserted again.
-- Amounts shown beside a category are not expenses, balances, or opening entries.
-- A category name does not assign a ledger account, tax treatment, or settlement.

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
            ('BIS'),
            ('Allowances'),
            ('Batelco'),
            ('BIC'),
            ('EDAMAH'),
            ('EWA Warehouse'),
            ('KAMAL SIR BY CASH'),
            ('Lawyer'),
            ('LMRA'),
            ('Marketing'),
            ('Martial Office Rent'),
            ('Office Maintenance'),
            ('Other Exp'),
            ('Petrol'),
            ('REFRESHMENT'),
            ('Salary'),
            ('Share'),
            ('SHIPMENT'),
            ('STC'),
            ('Transport'),
            ('Vehicle maintenance'),
            ('Warehouse Maintenance'),
            ('Warehouse Rent'),
            ('WATER'),
            ('WEB DEVELOPMENT')
    ) AS label(name)
    WHERE NOT EXISTS (
        SELECT 1 FROM expense_categories existing
        WHERE existing.company_id = p_company
          AND lower(regexp_replace(btrim(existing.name), '\s+', ' ', 'g'))
              = lower(regexp_replace(btrim(label.name), '\s+', ' ', 'g'))
    );
END;
$$;

SELECT seed_expense_categories(id) FROM companies;
