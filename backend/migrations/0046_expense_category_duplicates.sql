-- EDAMAH is the same category as EDAMA.
-- Other Exp is the same category as Other Expenses.
-- Expenses already filed under the extra name move to the kept category.
-- The extra name is archived so the picker shows one row.

UPDATE direct_expenses AS expenses
SET category_id = kept.id
FROM expense_categories AS extra
JOIN expense_categories AS kept
    ON kept.company_id = extra.company_id
   AND lower(btrim(kept.name)) = CASE lower(btrim(extra.name))
        WHEN 'edamah' THEN 'edama'
        WHEN 'other exp' THEN 'other expenses'
    END
WHERE expenses.company_id = extra.company_id
  AND expenses.category_id = extra.id
  AND lower(btrim(extra.name)) IN ('edamah', 'other exp');

UPDATE expense_categories AS extra
SET active = false,
    updated_at = now()
WHERE lower(btrim(extra.name)) IN ('edamah', 'other exp')
  AND EXISTS (
      SELECT 1
      FROM expense_categories AS kept
      WHERE kept.company_id = extra.company_id
        AND kept.id <> extra.id
        AND lower(btrim(kept.name)) = CASE lower(btrim(extra.name))
            WHEN 'edamah' THEN 'edama'
            WHEN 'other exp' THEN 'other expenses'
        END
  );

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
            ('EWA Warehouse'),
            ('KAMAL SIR BY CASH'),
            ('Lawyer'),
            ('LMRA'),
            ('Marketing'),
            ('Martial Office Rent'),
            ('Office Maintenance'),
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
