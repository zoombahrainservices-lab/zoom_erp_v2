-- Purchase lines may use an expense, an inventory asset, or a non-cash
-- fixed asset. Control accounts, including output VAT and accounts payable,
-- are never purchase accounts. A posted bill keeps the supplier's own
-- invoice reference. Existing posted rows are left as they are.

UPDATE accounting_accounts AS accounts
SET is_cash_equivalent = true
WHERE EXISTS (
    SELECT 1
    FROM control_accounts
    WHERE control_accounts.account_id = accounts.id
      AND control_accounts.role IN ('default_cash', 'default_bank')
);

CREATE OR REPLACE FUNCTION assert_purchase_account(
    p_company uuid,
    p_account uuid,
    p_classification text
) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    found_company uuid;
    found_type text;
    found_category text;
    found_active boolean;
    found_cash boolean;
BEGIN
    SELECT company_id, account_type, reporting_category, active, is_cash_equivalent
    INTO found_company, found_type, found_category, found_active, found_cash
    FROM accounting_accounts
    WHERE id = p_account
    FOR UPDATE;
    IF found_company IS NULL OR found_company <> p_company OR NOT found_active OR found_cash THEN
        RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM control_accounts
        WHERE company_id = p_company
          AND account_id = p_account
          AND role IN (
              'accounts_receivable',
              'accounts_payable',
              'opening_balance_equity',
              'sales_revenue',
              'vat_output',
              'vat_input',
              'default_cash',
              'default_bank',
              'employee_reimbursements'
          )
    ) THEN
        RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
    END IF;
    IF p_classification = 'expense'
       AND found_type = 'expense'
       AND found_category IN (
           'cost_of_sales', 'operating_expense', 'other_expense', 'finance_cost', 'income_tax'
       ) THEN
        RETURN;
    END IF;
    IF p_classification = 'inventory' AND found_type = 'asset' AND found_category = 'inventory' THEN
        RETURN;
    END IF;
    IF p_classification = 'asset' AND found_type = 'asset' AND found_category = 'asset' THEN
        RETURN;
    END IF;
    RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
END;
$$;

CREATE OR REPLACE FUNCTION supplier_bill_lines_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    parent_state text;
    tax_treatment text;
    tax_rate numeric;
BEGIN
    SELECT state INTO parent_state FROM supplier_bills WHERE id = COALESCE(NEW.bill_id, OLD.bill_id);
    IF parent_state IS DISTINCT FROM 'draft' AND current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    IF current_user <> 'zoom_migrator' AND NEW.recoverable IS TRUE THEN
        SELECT treatment, rate INTO tax_treatment, tax_rate
        FROM tax_codes
        WHERE id = NEW.tax_code_id;
        IF tax_treatment IS DISTINCT FROM 'standard' OR tax_rate IS NULL OR tax_rate <= 0 THEN
            NEW.recoverable := false;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = 'supplier_bills_posted_reference_check'
    ) THEN
        ALTER TABLE supplier_bills
            ADD CONSTRAINT supplier_bills_posted_reference_check
            CHECK (state <> 'posted' OR btrim(supplier_document_number) <> '') NOT VALID;
    END IF;
END;
$$;
