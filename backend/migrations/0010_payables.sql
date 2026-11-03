-- Supplier bills, direct expenses, supplier payments, and party opening
-- documents. A bill debits the chosen cost or asset account once and credits
-- payables once. A later payment debits payables and does not post the cost
-- again. Recoverable input VAT is posted to the tax code's input account.
-- Non-recoverable tax is added to the line account. The accountant marks
-- recoverability; this migration does not decide which purchases are blocked.

ALTER TABLE accounting_accounts
    ADD COLUMN is_cash_equivalent boolean NOT NULL DEFAULT false;

ALTER TABLE accounting_accounts DROP CONSTRAINT accounting_accounts_category_check;
ALTER TABLE accounting_accounts
    ADD CONSTRAINT accounting_accounts_category_check CHECK (
        (account_type = 'asset' AND reporting_category IN ('asset', 'inventory'))
        OR (account_type = 'liability' AND reporting_category = 'liability')
        OR (account_type = 'equity' AND reporting_category = 'equity')
        OR (account_type = 'income' AND reporting_category IN ('revenue', 'other_income'))
        OR (
            account_type = 'expense'
            AND reporting_category IN (
                'cost_of_sales', 'operating_expense', 'other_expense',
                'finance_cost', 'income_tax'
            )
        )
    );

ALTER TABLE control_accounts DROP CONSTRAINT control_accounts_role_check;
ALTER TABLE control_accounts
    ADD CONSTRAINT control_accounts_role_check CHECK (
        role IN (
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
    );

CREATE OR REPLACE FUNCTION control_accounts_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    found_type text;
    found_company uuid;
    expected text;
BEGIN
    SELECT account_type, company_id
    INTO found_type, found_company
    FROM accounting_accounts
    WHERE id = NEW.account_id;
    IF found_company IS NULL OR found_company IS DISTINCT FROM NEW.company_id THEN
        RAISE EXCEPTION 'cross_company_account' USING ERRCODE = '23514';
    END IF;
    expected := CASE NEW.role
        WHEN 'accounts_receivable' THEN 'asset'
        WHEN 'accounts_payable' THEN 'liability'
        WHEN 'opening_balance_equity' THEN 'equity'
        WHEN 'sales_revenue' THEN 'income'
        WHEN 'vat_output' THEN 'liability'
        WHEN 'vat_input' THEN 'asset'
        WHEN 'default_cash' THEN 'asset'
        WHEN 'default_bank' THEN 'asset'
        WHEN 'employee_reimbursements' THEN 'liability'
        ELSE NULL
    END;
    IF expected IS NULL OR found_type IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'control_account_type' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

ALTER TABLE tax_codes
    ADD COLUMN input_account_id uuid REFERENCES accounting_accounts (id);

CREATE OR REPLACE FUNCTION tax_codes_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    found_type text;
    found_company uuid;
BEGIN
    IF NEW.treatment = 'standard' THEN
        IF NEW.rate <> 10 OR NEW.output_account_id IS NULL THEN
            RAISE EXCEPTION 'tax_rate' USING ERRCODE = '23514';
        END IF;
        SELECT account_type, company_id
        INTO found_type, found_company
        FROM accounting_accounts
        WHERE id = NEW.output_account_id;
        IF found_company IS NULL OR found_company IS DISTINCT FROM NEW.company_id
           OR found_type IS DISTINCT FROM 'liability' THEN
            RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
        END IF;
        IF NEW.input_account_id IS NOT NULL THEN
            SELECT account_type, company_id
            INTO found_type, found_company
            FROM accounting_accounts
            WHERE id = NEW.input_account_id;
            IF found_company IS NULL OR found_company IS DISTINCT FROM NEW.company_id
               OR found_type IS DISTINCT FROM 'asset' THEN
                RAISE EXCEPTION 'input_vat_account' USING ERRCODE = '23514';
            END IF;
        END IF;
    ELSIF NEW.rate <> 0 OR NEW.output_account_id IS NOT NULL OR NEW.input_account_id IS NOT NULL THEN
        RAISE EXCEPTION 'tax_treatment' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

ALTER TABLE document_sequences DROP CONSTRAINT document_sequences_kind_check;
ALTER TABLE document_sequences
    ADD CONSTRAINT document_sequences_kind_check CHECK (
        document_kind IN (
            'quotation',
            'invoice',
            'customer_credit',
            'receipt',
            'bill',
            'supplier_credit',
            'payment',
            'expense',
            'receivable_opening',
            'payable_opening'
        )
    );

ALTER TABLE journals DROP CONSTRAINT journals_source_check;
ALTER TABLE journals
    ADD CONSTRAINT journals_source_check CHECK (
        source_kind IS NULL OR source_kind IN (
            'opening',
            'opening_reversed',
            'sales_invoice',
            'customer_receipt',
            'supplier_bill',
            'supplier_payment',
            'direct_expense',
            'party_opening'
        )
    );

CREATE TABLE supplier_bills (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    contact_id uuid REFERENCES organization_contacts (id) ON DELETE SET NULL,
    vertical_id uuid,
    state text NOT NULL DEFAULT 'draft',
    version bigint NOT NULL DEFAULT 1,
    bill_date date NOT NULL,
    supply_date date,
    due_date date NOT NULL,
    supplier_document_number text NOT NULL DEFAULT '',
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    document_number text,
    subtotal numeric NOT NULL,
    discount_total numeric NOT NULL,
    tax_total numeric NOT NULL,
    total numeric NOT NULL,
    supplier_name text NOT NULL DEFAULT '',
    supplier_address text NOT NULL DEFAULT '',
    supplier_tax_identifier text NOT NULL DEFAULT '',
    contact_name text NOT NULL DEFAULT '',
    company_legal_name text NOT NULL DEFAULT '',
    company_address text NOT NULL DEFAULT '',
    company_tax_identifier text NOT NULL DEFAULT '',
    company_phone text NOT NULL DEFAULT '',
    company_email text NOT NULL DEFAULT '',
    journal_id uuid REFERENCES journals (id),
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT supplier_bills_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT supplier_bills_state_check CHECK (state IN ('draft', 'posted', 'cancelled')),
    CONSTRAINT supplier_bills_version_check CHECK (version > 0),
    CONSTRAINT supplier_bills_dates_check CHECK (due_date >= bill_date),
    CONSTRAINT supplier_bills_supplier_number_check CHECK (char_length(supplier_document_number) <= 40),
    CONSTRAINT supplier_bills_reference_check CHECK (char_length(reference) <= 40),
    CONSTRAINT supplier_bills_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT supplier_bills_money_check CHECK (
        scale(subtotal) <= 3 AND scale(discount_total) <= 3
        AND scale(tax_total) <= 3 AND scale(total) <= 3
        AND subtotal >= 0 AND discount_total >= 0 AND tax_total >= 0 AND total >= 0
        AND subtotal = subtotal AND total = total
    )
);

CREATE UNIQUE INDEX supplier_bills_number_key
    ON supplier_bills (company_id, document_number)
    WHERE document_number IS NOT NULL;

CREATE UNIQUE INDEX supplier_bills_supplier_number_key
    ON supplier_bills (company_id, organization_id, lower(btrim(supplier_document_number)))
    WHERE state = 'posted' AND btrim(supplier_document_number) <> '';

CREATE INDEX supplier_bills_company_idx
    ON supplier_bills (company_id, created_at DESC, id DESC);

CREATE TABLE supplier_bill_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    bill_id uuid NOT NULL REFERENCES supplier_bills (id) ON DELETE CASCADE,
    line_number integer NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    unit_price numeric NOT NULL,
    discount_kind text NOT NULL,
    discount_value numeric NOT NULL,
    tax_code_id uuid NOT NULL REFERENCES tax_codes (id),
    account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    classification text NOT NULL,
    recoverable boolean NOT NULL,
    extended_amount numeric NOT NULL,
    discount_amount numeric NOT NULL,
    net_amount numeric NOT NULL,
    tax_amount numeric NOT NULL,
    line_total numeric NOT NULL,
    tax_code text NOT NULL DEFAULT '',
    tax_name text NOT NULL DEFAULT '',
    tax_treatment text NOT NULL DEFAULT '',
    tax_rate numeric,
    input_account_id uuid,
    UNIQUE (bill_id, line_number),
    CONSTRAINT supplier_bill_lines_number_check CHECK (line_number > 0),
    CONSTRAINT supplier_bill_lines_description_check CHECK (
        char_length(btrim(description)) BETWEEN 1 AND 200
    ),
    CONSTRAINT supplier_bill_lines_classification_check CHECK (
        classification IN ('expense', 'inventory', 'asset')
    ),
    CONSTRAINT supplier_bill_lines_discount_kind_check CHECK (
        discount_kind IN ('percent', 'amount')
    ),
    CONSTRAINT supplier_bill_lines_quantity_check CHECK (
        quantity > 0 AND scale(quantity) <= 4 AND quantity <= 999999999999.9999
    ),
    CONSTRAINT supplier_bill_lines_price_check CHECK (
        unit_price >= 0 AND scale(unit_price) <= 3 AND unit_price <= 99999999999999999.999
    ),
    CONSTRAINT supplier_bill_lines_money_check CHECK (
        scale(extended_amount) <= 3 AND scale(discount_amount) <= 3
        AND scale(net_amount) <= 3 AND scale(tax_amount) <= 3 AND scale(line_total) <= 3
        AND extended_amount >= 0 AND discount_amount >= 0 AND net_amount >= 0
        AND tax_amount >= 0 AND line_total >= 0
    )
);

CREATE TABLE direct_expenses (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid REFERENCES organizations (id),
    vertical_id uuid,
    settlement text NOT NULL,
    state text NOT NULL DEFAULT 'draft',
    version bigint NOT NULL DEFAULT 1,
    expense_date date NOT NULL,
    cash_account_id uuid REFERENCES accounting_accounts (id),
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    supplier_document_number text NOT NULL DEFAULT '',
    document_number text,
    subtotal numeric NOT NULL,
    discount_total numeric NOT NULL,
    tax_total numeric NOT NULL,
    total numeric NOT NULL,
    payee_name text NOT NULL DEFAULT '',
    journal_id uuid REFERENCES journals (id),
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT direct_expenses_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT direct_expenses_settlement_check CHECK (settlement IN ('paid', 'employee')),
    CONSTRAINT direct_expenses_state_check CHECK (state IN ('draft', 'posted', 'cancelled')),
    CONSTRAINT direct_expenses_version_check CHECK (version > 0),
    CONSTRAINT direct_expenses_reference_check CHECK (char_length(reference) <= 40),
    CONSTRAINT direct_expenses_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT direct_expenses_supplier_number_check CHECK (char_length(supplier_document_number) <= 40),
    CONSTRAINT direct_expenses_money_check CHECK (
        scale(subtotal) <= 3 AND scale(discount_total) <= 3
        AND scale(tax_total) <= 3 AND scale(total) <= 3
        AND subtotal >= 0 AND discount_total >= 0 AND tax_total >= 0 AND total >= 0
        AND total = total
    )
);

CREATE UNIQUE INDEX direct_expenses_number_key
    ON direct_expenses (company_id, document_number)
    WHERE document_number IS NOT NULL;

CREATE INDEX direct_expenses_company_idx
    ON direct_expenses (company_id, created_at DESC, id DESC);

CREATE TABLE direct_expense_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    expense_id uuid NOT NULL REFERENCES direct_expenses (id) ON DELETE CASCADE,
    line_number integer NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    unit_price numeric NOT NULL,
    discount_kind text NOT NULL,
    discount_value numeric NOT NULL,
    tax_code_id uuid NOT NULL REFERENCES tax_codes (id),
    account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    classification text NOT NULL,
    recoverable boolean NOT NULL,
    extended_amount numeric NOT NULL,
    discount_amount numeric NOT NULL,
    net_amount numeric NOT NULL,
    tax_amount numeric NOT NULL,
    line_total numeric NOT NULL,
    input_account_id uuid,
    UNIQUE (expense_id, line_number),
    CONSTRAINT direct_expense_lines_classification_check CHECK (
        classification IN ('expense', 'inventory', 'asset')
    ),
    CONSTRAINT direct_expense_lines_discount_kind_check CHECK (
        discount_kind IN ('percent', 'amount')
    ),
    CONSTRAINT direct_expense_lines_quantity_check CHECK (
        quantity > 0 AND scale(quantity) <= 4
    ),
    CONSTRAINT direct_expense_lines_money_check CHECK (
        scale(extended_amount) <= 3 AND scale(discount_amount) <= 3
        AND scale(net_amount) <= 3 AND scale(tax_amount) <= 3 AND scale(line_total) <= 3
        AND net_amount >= 0 AND tax_amount >= 0 AND line_total >= 0
    )
);

CREATE TABLE supplier_payments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    vertical_id uuid,
    liability_role text NOT NULL,
    payment_date date NOT NULL,
    cash_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    amount numeric NOT NULL,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    document_number text NOT NULL,
    state text NOT NULL,
    journal_id uuid NOT NULL REFERENCES journals (id),
    reversal_journal_id uuid REFERENCES journals (id),
    reversal_date date,
    reversal_reason text,
    supplier_name text NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT supplier_payments_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT supplier_payments_role_check CHECK (
        liability_role IN ('accounts_payable', 'employee_reimbursements')
    ),
    CONSTRAINT supplier_payments_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT supplier_payments_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999 AND amount = amount
    ),
    CONSTRAINT supplier_payments_reference_check CHECK (char_length(reference) <= 80),
    CONSTRAINT supplier_payments_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT supplier_payments_reversal_shape_check CHECK (
        (state = 'posted' AND reversal_journal_id IS NULL AND reversal_date IS NULL)
        OR (state = 'reversed' AND reversal_journal_id IS NOT NULL AND reversal_date IS NOT NULL)
    )
);

CREATE UNIQUE INDEX supplier_payments_number_key
    ON supplier_payments (company_id, document_number);

CREATE INDEX supplier_payments_supplier_idx
    ON supplier_payments (company_id, organization_id, payment_date, id);

CREATE TABLE supplier_payment_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    payment_id uuid NOT NULL REFERENCES supplier_payments (id) ON DELETE CASCADE,
    bill_id uuid REFERENCES supplier_bills (id),
    expense_id uuid REFERENCES direct_expenses (id),
    opening_id uuid,
    vertical_id uuid,
    amount numeric NOT NULL,
    allocation_date date NOT NULL,
    release_date date,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT supplier_payment_allocations_target_check CHECK (
        (bill_id IS NOT NULL AND expense_id IS NULL AND opening_id IS NULL)
        OR (bill_id IS NULL AND expense_id IS NOT NULL AND opening_id IS NULL)
        OR (bill_id IS NULL AND expense_id IS NULL AND opening_id IS NOT NULL)
    ),
    CONSTRAINT supplier_payment_allocations_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999 AND amount = amount
    ),
    CONSTRAINT supplier_payment_allocations_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id)
);

CREATE INDEX supplier_payment_allocations_bill_idx
    ON supplier_payment_allocations (bill_id);
CREATE INDEX supplier_payment_allocations_expense_idx
    ON supplier_payment_allocations (expense_id);
CREATE INDEX supplier_payment_allocations_payment_idx
    ON supplier_payment_allocations (payment_id);

CREATE TABLE party_openings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    vertical_id uuid,
    kind text NOT NULL,
    state text NOT NULL DEFAULT 'posted',
    document_date date NOT NULL,
    due_date date NOT NULL,
    amount numeric NOT NULL,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    document_number text NOT NULL,
    journal_id uuid NOT NULL REFERENCES journals (id),
    reversal_journal_id uuid REFERENCES journals (id),
    reversal_date date,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT party_openings_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT party_openings_kind_check CHECK (kind IN ('receivable', 'payable')),
    CONSTRAINT party_openings_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT party_openings_dates_check CHECK (due_date >= document_date),
    CONSTRAINT party_openings_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999 AND amount = amount
    ),
    CONSTRAINT party_openings_reference_check CHECK (char_length(reference) <= 40),
    CONSTRAINT party_openings_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT party_openings_reversal_shape_check CHECK (
        (state = 'posted' AND reversal_journal_id IS NULL AND reversal_date IS NULL)
        OR (state = 'reversed' AND reversal_journal_id IS NOT NULL AND reversal_date IS NOT NULL)
    )
);

CREATE UNIQUE INDEX party_openings_number_key
    ON party_openings (company_id, document_number);

CREATE INDEX party_openings_party_idx
    ON party_openings (company_id, organization_id, kind, document_date);

ALTER TABLE supplier_payment_allocations
    ADD CONSTRAINT supplier_payment_allocations_opening_fkey
    FOREIGN KEY (opening_id) REFERENCES party_openings (id);
CREATE INDEX supplier_payment_allocations_opening_idx
    ON supplier_payment_allocations (opening_id);

ALTER TABLE receipt_allocations ALTER COLUMN invoice_id DROP NOT NULL;
ALTER TABLE receipt_allocations
    ADD COLUMN opening_id uuid REFERENCES party_openings (id);
ALTER TABLE receipt_allocations
    ADD CONSTRAINT receipt_allocations_target_check CHECK (
        (invoice_id IS NOT NULL AND opening_id IS NULL)
        OR (invoice_id IS NULL AND opening_id IS NOT NULL)
    );

CREATE TABLE document_attachments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    source_kind text NOT NULL,
    source_id uuid NOT NULL,
    file_name text NOT NULL,
    content_type text NOT NULL,
    byte_size integer NOT NULL,
    content bytea NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT document_attachments_kind_check CHECK (
        source_kind IN ('supplier_bill', 'direct_expense', 'supplier_payment')
    ),
    CONSTRAINT document_attachments_name_check CHECK (
        char_length(btrim(file_name)) BETWEEN 1 AND 160
    ),
    CONSTRAINT document_attachments_type_check CHECK (
        content_type IN ('application/pdf', 'image/jpeg', 'image/png', 'image/webp')
    ),
    CONSTRAINT document_attachments_size_check CHECK (
        byte_size > 0 AND byte_size <= 4000000 AND octet_length(content) = byte_size
    )
);

CREATE INDEX document_attachments_source_idx
    ON document_attachments (company_id, source_kind, source_id);

CREATE TABLE purchase_idempotency_keys (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    action text NOT NULL,
    idempotency_key text NOT NULL,
    request_fingerprint text NOT NULL,
    document_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, action, idempotency_key),
    CONSTRAINT purchase_idempotency_action_check CHECK (
        action IN (
            'post_bill',
            'post_payment',
            'allocate_payment',
            'reverse_payment',
            'post_expense',
            'post_party_opening',
            'allocate_opening'
        )
    ),
    CONSTRAINT purchase_idempotency_key_length CHECK (char_length(idempotency_key) BETWEEN 8 AND 80)
);

CREATE FUNCTION supplier_bills_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.state <> 'draft' AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF current_user = 'zoom_migrator' THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'INSERT' AND NEW.state <> 'draft' THEN
        RAISE EXCEPTION 'bill_post_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.state <> 'draft' THEN
        RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.state NOT IN ('draft', 'cancelled') THEN
        RAISE EXCEPTION 'bill_post_required' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_bills_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_bills
FOR EACH ROW
EXECUTE FUNCTION supplier_bills_guard();

CREATE FUNCTION supplier_bill_lines_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    parent_state text;
BEGIN
    SELECT state INTO parent_state FROM supplier_bills WHERE id = COALESCE(NEW.bill_id, OLD.bill_id);
    IF parent_state IS DISTINCT FROM 'draft' AND current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_bill_lines_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_bill_lines
FOR EACH ROW
EXECUTE FUNCTION supplier_bill_lines_guard();

CREATE FUNCTION direct_expenses_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_user = 'zoom_migrator' THEN
        IF TG_OP = 'DELETE' THEN
            RETURN OLD;
        END IF;
        RETURN NEW;
    END IF;
    IF TG_OP = 'DELETE' THEN
        IF OLD.state <> 'draft' THEN
            RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF TG_OP = 'INSERT' AND NEW.state <> 'draft' THEN
        RAISE EXCEPTION 'expense_post_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.state <> 'draft' THEN
        RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER direct_expenses_guard
BEFORE INSERT OR UPDATE OR DELETE ON direct_expenses
FOR EACH ROW
EXECUTE FUNCTION direct_expenses_guard();

CREATE FUNCTION direct_expense_lines_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    parent_state text;
BEGIN
    SELECT state INTO parent_state
    FROM direct_expenses
    WHERE id = COALESCE(NEW.expense_id, OLD.expense_id);
    IF parent_state IS DISTINCT FROM 'draft' AND current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER direct_expense_lines_guard
BEFORE INSERT OR UPDATE OR DELETE ON direct_expense_lines
FOR EACH ROW
EXECUTE FUNCTION direct_expense_lines_guard();

CREATE FUNCTION supplier_payments_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'payment_locked' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_payments_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_payments
FOR EACH ROW
EXECUTE FUNCTION supplier_payments_guard();

CREATE FUNCTION supplier_payment_allocations_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'payment_locked' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_payment_allocations_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_payment_allocations
FOR EACH ROW
EXECUTE FUNCTION supplier_payment_allocations_guard();

CREATE FUNCTION purchase_take_idempotency(
    p_company uuid,
    p_action text,
    p_key text,
    p_fingerprint text
) RETURNS uuid
LANGUAGE plpgsql
AS $$
DECLARE
    existing_document uuid;
    existing_fingerprint text;
BEGIN
    IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,80}$' THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':' || p_action || ':' || p_key, 42));
    SELECT document_id, request_fingerprint
    INTO existing_document, existing_fingerprint
    FROM purchase_idempotency_keys
    WHERE company_id = p_company AND action = p_action AND idempotency_key = p_key;
    IF FOUND THEN
        IF existing_fingerprint IS DISTINCT FROM p_fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        RETURN existing_document;
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION purchase_line_cost(p_net numeric, p_tax numeric, p_recoverable boolean) RETURNS numeric
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT p_net + CASE WHEN p_recoverable THEN 0 ELSE p_tax END;
$$;

CREATE FUNCTION assert_purchase_account(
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
    IF found_company IS NULL OR found_company <> p_company OR NOT found_active THEN
        RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
    END IF;
    IF p_classification = 'expense' AND found_type = 'expense' THEN
        RETURN;
    END IF;
    IF p_classification = 'inventory' AND found_type = 'asset' AND found_category = 'inventory' THEN
        RETURN;
    END IF;
    IF p_classification = 'asset' AND found_type = 'asset' AND found_category = 'asset' AND NOT found_cash THEN
        RETURN;
    END IF;
    RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
END;
$$;

CREATE FUNCTION post_supplier_bill(
    p_company uuid,
    p_bill uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (bill_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry supplier_bills%ROWTYPE;
    party organizations%ROWTYPE;
    contact_label text;
    profile accounting_settings%ROWTYPE;
    line supplier_bill_lines%ROWTYPE;
    amounts record;
    tax tax_codes%ROWTYPE;
    payable uuid;
    period_id uuid;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    header_subtotal numeric;
    header_discount numeric;
    header_tax numeric;
    header_total numeric;
BEGIN
    fingerprint := p_bill::text || '|' || p_version::text;
    existing_document := purchase_take_idempotency(p_company, 'post_bill', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        bill_id := existing_document;
        SELECT supplier_bills.journal_id, supplier_bills.document_number
        INTO journal_id, document_number
        FROM supplier_bills
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry
    FROM supplier_bills
    WHERE id = p_bill AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'draft' THEN
        RAISE EXCEPTION 'bill_not_draft' USING ERRCODE = '23514';
    END IF;
    IF entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'stale_version' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open'
      AND entry.bill_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party
    FROM organizations
    WHERE id = entry.organization_id AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND OR NOT party.is_supplier OR NOT party.active THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    contact_label := '';
    IF entry.contact_id IS NOT NULL THEN
        SELECT name INTO contact_label
        FROM organization_contacts
        WHERE id = entry.contact_id AND organization_id = party.id;
        IF contact_label IS NULL THEN
            RAISE EXCEPTION 'contact_mismatch' USING ERRCODE = '23514';
        END IF;
    END IF;
    SELECT account_id INTO payable
    FROM control_accounts
    WHERE company_id = p_company AND role = 'accounts_payable'
    FOR SHARE;
    IF payable IS NULL THEN
        RAISE EXCEPTION 'payable_required' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM supplier_bill_lines WHERE bill_id = entry.id) THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;

    FOR line IN
        SELECT * FROM supplier_bill_lines WHERE bill_id = entry.id ORDER BY line_number FOR UPDATE
    LOOP
        PERFORM assert_purchase_account(p_company, line.account_id, line.classification);
        SELECT * INTO tax FROM tax_codes WHERE id = line.tax_code_id FOR SHARE;
        IF NOT FOUND OR tax.company_id <> p_company OR NOT tax.active THEN
            RAISE EXCEPTION 'tax_code_inactive' USING ERRCODE = '23514';
        END IF;
        IF line.recoverable AND tax.rate > 0 AND tax.input_account_id IS NULL THEN
            RAISE EXCEPTION 'input_vat_required' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO amounts
        FROM sales_line_amounts(
            line.quantity, line.unit_price, line.discount_kind, line.discount_value, tax.rate
        );
        IF amounts.net_amount IS DISTINCT FROM line.net_amount
           OR amounts.tax_amount IS DISTINCT FROM line.tax_amount
           OR amounts.line_total IS DISTINCT FROM line.line_total
           OR amounts.extended_amount IS DISTINCT FROM line.extended_amount
           OR amounts.discount_amount IS DISTINCT FROM line.discount_amount THEN
            RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
        END IF;
        UPDATE supplier_bill_lines
        SET tax_code = tax.code,
            tax_name = tax.name,
            tax_treatment = tax.treatment,
            tax_rate = tax.rate,
            input_account_id = CASE WHEN line.recoverable THEN tax.input_account_id ELSE NULL END
        WHERE id = line.id;
    END LOOP;

    SELECT COALESCE(SUM(extended_amount), 0), COALESCE(SUM(discount_amount), 0),
           COALESCE(SUM(tax_amount), 0), COALESCE(SUM(line_total), 0)
    INTO header_subtotal, header_discount, header_tax, header_total
    FROM supplier_bill_lines
    WHERE bill_id = entry.id;
    IF header_total <= 0
       OR header_subtotal IS DISTINCT FROM entry.subtotal
       OR header_discount IS DISTINCT FROM entry.discount_total
       OR header_tax IS DISTINCT FROM entry.tax_total
       OR header_total IS DISTINCT FROM entry.total THEN
        RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO profile FROM accounting_settings WHERE company_id = p_company;
    assigned := allocate_document_number(p_company, 'bill');
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, entry.bill_date, left('Supplier bill ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'supplier_bill', entry.id
    ) RETURNING id, version INTO new_journal, journal_version;

    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id,
           line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, account_id,
               'Purchase cost'::text AS line_description,
               SUM(purchase_line_cost(net_amount, tax_amount, recoverable)) AS debit,
               0::numeric AS credit
        FROM supplier_bill_lines
        WHERE bill_id = entry.id
          AND purchase_line_cost(net_amount, tax_amount, recoverable) > 0
        GROUP BY account_id
        UNION ALL
        SELECT 1, input_account_id, 'Input VAT', SUM(tax_amount), 0::numeric
        FROM supplier_bill_lines
        WHERE bill_id = entry.id AND recoverable AND tax_amount > 0
        GROUP BY input_account_id
        UNION ALL
        SELECT 2, payable, 'Accounts payable', 0::numeric, header_total
    ) AS posted_lines;

    internal_key := 'sb' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);

    UPDATE supplier_bills
    SET state = 'posted',
        document_number = assigned,
        journal_id = new_journal,
        supply_date = COALESCE(supply_date, bill_date),
        supplier_name = party.name,
        supplier_address = party.billing_address,
        supplier_tax_identifier = party.tax_identifier,
        contact_name = contact_label,
        company_legal_name = profile.legal_name,
        company_address = profile.address,
        company_tax_identifier = profile.tax_identifier,
        company_phone = profile.phone,
        company_email = profile.email,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;

    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_bill', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'supplier_bill_posted', 'success', p_actor, p_company, new_journal, 'supplier bill posted'
    );
    bill_id := entry.id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_direct_expense(
    p_company uuid,
    p_expense uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (expense_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry direct_expenses%ROWTYPE;
    party organizations%ROWTYPE;
    payee text := '';
    line direct_expense_lines%ROWTYPE;
    amounts record;
    tax tax_codes%ROWTYPE;
    credit_account uuid;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    period_id uuid;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    header_subtotal numeric;
    header_discount numeric;
    header_tax numeric;
    header_total numeric;
    credit_label text;
BEGIN
    fingerprint := p_expense::text || '|' || p_version::text;
    existing_document := purchase_take_idempotency(p_company, 'post_expense', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        expense_id := existing_document;
        SELECT direct_expenses.journal_id, direct_expenses.document_number
        INTO journal_id, document_number
        FROM direct_expenses WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM direct_expenses WHERE id = p_expense AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'draft' OR entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'expense_not_draft' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND entry.expense_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    IF entry.settlement = 'employee' THEN
        IF entry.organization_id IS NULL THEN
            RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO party FROM organizations
        WHERE id = entry.organization_id AND company_id = p_company FOR SHARE;
        IF NOT FOUND OR NOT party.is_supplier OR NOT party.active THEN
            RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
        END IF;
        payee := party.name;
        SELECT account_id INTO credit_account FROM control_accounts
        WHERE company_id = p_company AND role = 'employee_reimbursements';
        IF credit_account IS NULL THEN
            RAISE EXCEPTION 'employee_payable_required' USING ERRCODE = '23514';
        END IF;
        credit_label := 'Employee reimbursement';
    ELSE
        IF entry.cash_account_id IS NULL THEN
            RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
        END IF;
        SELECT company_id, account_type, active
        INTO cash_company, cash_type, cash_active
        FROM accounting_accounts WHERE id = entry.cash_account_id FOR SHARE;
        IF cash_company IS DISTINCT FROM p_company OR cash_type IS DISTINCT FROM 'asset' OR NOT cash_active THEN
            RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
        END IF;
        credit_account := entry.cash_account_id;
        credit_label := 'Cash paid';
        IF entry.organization_id IS NOT NULL THEN
            SELECT * INTO party FROM organizations
            WHERE id = entry.organization_id AND company_id = p_company;
            IF NOT FOUND OR NOT party.is_supplier THEN
                RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
            END IF;
            payee := party.name;
        END IF;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM direct_expense_lines WHERE expense_id = entry.id) THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    FOR line IN
        SELECT * FROM direct_expense_lines WHERE expense_id = entry.id ORDER BY line_number FOR UPDATE
    LOOP
        PERFORM assert_purchase_account(p_company, line.account_id, line.classification);
        IF line.account_id = credit_account THEN
            RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO tax FROM tax_codes WHERE id = line.tax_code_id;
        IF NOT FOUND OR tax.company_id <> p_company OR NOT tax.active THEN
            RAISE EXCEPTION 'tax_code_inactive' USING ERRCODE = '23514';
        END IF;
        IF line.recoverable AND tax.rate > 0 AND tax.input_account_id IS NULL THEN
            RAISE EXCEPTION 'input_vat_required' USING ERRCODE = '23514';
        END IF;
        IF line.recoverable AND tax.input_account_id = credit_account THEN
            RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO amounts FROM sales_line_amounts(
            line.quantity, line.unit_price, line.discount_kind, line.discount_value, tax.rate
        );
        IF amounts.net_amount IS DISTINCT FROM line.net_amount
           OR amounts.tax_amount IS DISTINCT FROM line.tax_amount
           OR amounts.line_total IS DISTINCT FROM line.line_total THEN
            RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
        END IF;
        UPDATE direct_expense_lines
        SET input_account_id = CASE WHEN line.recoverable THEN tax.input_account_id ELSE NULL END
        WHERE id = line.id;
    END LOOP;
    SELECT COALESCE(SUM(extended_amount), 0), COALESCE(SUM(discount_amount), 0),
           COALESCE(SUM(tax_amount), 0), COALESCE(SUM(line_total), 0)
    INTO header_subtotal, header_discount, header_tax, header_total
    FROM direct_expense_lines WHERE expense_id = entry.id;
    IF header_total <= 0
       OR header_total IS DISTINCT FROM entry.total
       OR header_tax IS DISTINCT FROM entry.tax_total
       OR header_subtotal IS DISTINCT FROM entry.subtotal
       OR header_discount IS DISTINCT FROM entry.discount_total THEN
        RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
    END IF;
    assigned := allocate_document_number(p_company, 'expense');
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, entry.expense_date, left('Expense ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'direct_expense', entry.id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id,
           line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, account_id, 'Expense'::text AS line_description,
               SUM(purchase_line_cost(net_amount, tax_amount, recoverable)) AS debit,
               0::numeric AS credit
        FROM direct_expense_lines
        WHERE expense_id = entry.id
          AND purchase_line_cost(net_amount, tax_amount, recoverable) > 0
        GROUP BY account_id
        UNION ALL
        SELECT 1, input_account_id, 'Input VAT', SUM(tax_amount), 0::numeric
        FROM direct_expense_lines
        WHERE expense_id = entry.id AND recoverable AND tax_amount > 0
        GROUP BY input_account_id
        UNION ALL
        SELECT 2, credit_account, credit_label, 0::numeric, header_total
    ) AS posted_lines;
    internal_key := 'ex' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);
    UPDATE direct_expenses
    SET state = 'posted',
        document_number = assigned,
        journal_id = new_journal,
        payee_name = payee,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_expense', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'direct_expense_posted', 'success', p_actor, p_company, new_journal, 'direct expense posted'
    );
    expense_id := entry.id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_supplier_payment(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_amount numeric,
    p_reference text,
    p_description text,
    p_role text,
    p_allocations jsonb
) RETURNS TABLE (payment_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    party organizations%ROWTYPE;
    payable uuid;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    period_id uuid;
    element jsonb;
    target_id uuid;
    allocation_amount numeric;
    allocated_total numeric := 0;
    seen_ids uuid[] := ARRAY[]::uuid[];
    target_company uuid;
    target_party uuid;
    target_state text;
    target_settlement text;
    outstanding numeric;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    new_payment uuid;
    reference_text text;
    description_text text;
BEGIN
    IF p_role NOT IN ('accounts_payable', 'employee_reimbursements') THEN
        RAISE EXCEPTION 'payment_role' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 OR p_amount > 99999999999999999.999 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'target_id', item->>'target_id',
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY item->>'target_id'), '[]'::jsonb)
    INTO normalized
    FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item;
    fingerprint := p_organization::text || '|' || p_date::text || '|' || p_cash_account::text
        || '|' || sales_money_text(p_amount) || '|' || p_role || '|' || reference_text
        || '|' || description_text || '|' || normalized::text;
    existing_document := purchase_take_idempotency(p_company, 'post_payment', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        payment_id := existing_document;
        SELECT supplier_payments.journal_id, supplier_payments.document_number
        INTO journal_id, document_number
        FROM supplier_payments WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party FROM organizations
    WHERE id = p_organization AND company_id = p_company FOR SHARE;
    IF NOT FOUND OR NOT party.is_supplier OR NOT party.active THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO payable FROM control_accounts
    WHERE company_id = p_company AND role = p_role FOR SHARE;
    IF payable IS NULL THEN
        RAISE EXCEPTION 'payable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, account_type, active INTO cash_company, cash_type, cash_active
    FROM accounting_accounts WHERE id = p_cash_account FOR SHARE;
    IF cash_company IS NULL OR cash_company <> p_company OR cash_type <> 'asset'
       OR NOT cash_active OR p_cash_account = payable THEN
        RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
    END IF;
    FOR element IN
        SELECT item FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item
        ORDER BY (item->>'target_id')
    LOOP
        target_id := (element->>'target_id')::uuid;
        allocation_amount := (element->>'amount')::numeric;
        IF allocation_amount IS NULL OR allocation_amount <= 0 OR scale(allocation_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF target_id = ANY(seen_ids) THEN
            RAISE EXCEPTION 'duplicate_invoice_allocation' USING ERRCODE = '23514';
        END IF;
        seen_ids := array_append(seen_ids, target_id);
        IF p_role = 'accounts_payable' THEN
            SELECT company_id, organization_id, state, total - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE bill_id = supplier_bills.id AND release_date IS NULL
            ), 0)
            INTO target_company, target_party, target_state, outstanding
            FROM supplier_bills WHERE id = target_id FOR UPDATE;
            IF target_company IS NULL THEN
                SELECT company_id, organization_id, 'posted', amount - COALESCE((
                    SELECT SUM(amount) FROM supplier_payment_allocations
                    WHERE opening_id = party_openings.id AND release_date IS NULL
                ), 0)
                INTO target_company, target_party, target_state, outstanding
                FROM party_openings
                WHERE id = target_id AND kind = 'payable'
                  AND (reversal_date IS NULL)
                FOR UPDATE;
            END IF;
            IF target_company IS NULL OR target_company <> p_company THEN
                RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
            END IF;
            IF target_state IS DISTINCT FROM 'posted' OR target_party IS DISTINCT FROM p_organization THEN
                RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
            END IF;
        ELSE
            SELECT company_id, organization_id, state, settlement, total - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE expense_id = direct_expenses.id AND release_date IS NULL
            ), 0)
            INTO target_company, target_party, target_state, target_settlement, outstanding
            FROM direct_expenses WHERE id = target_id FOR UPDATE;
            IF target_company IS NULL OR target_company <> p_company THEN
                RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
            END IF;
            IF target_state IS DISTINCT FROM 'posted' OR target_settlement IS DISTINCT FROM 'employee'
               OR target_party IS DISTINCT FROM p_organization THEN
                RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
            END IF;
        END IF;
        IF allocation_amount > outstanding THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
        allocated_total := allocated_total + allocation_amount;
    END LOOP;
    IF allocated_total > p_amount THEN
        RAISE EXCEPTION 'allocation_exceeds_receipt' USING ERRCODE = '23514';
    END IF;
    assigned := allocate_document_number(p_company, 'payment');
    new_payment := gen_random_uuid();
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left('Supplier payment ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'supplier_payment', new_payment
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_journal, 1, payable, 'Supplier payable', p_amount, 0),
        (new_journal, 2, p_cash_account, 'Cash or bank', 0, p_amount);
    internal_key := 'sp' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);
    INSERT INTO supplier_payments (
        id, company_id, organization_id, liability_role, payment_date, cash_account_id, amount,
        reference, description, document_number, state, journal_id, supplier_name, created_by
    ) VALUES (
        new_payment, p_company, p_organization, p_role, p_date, p_cash_account, p_amount,
        reference_text, description_text, assigned, 'posted', new_journal, party.name, p_actor
    );
    INSERT INTO supplier_payment_allocations (
        company_id, payment_id, bill_id, expense_id, opening_id, amount, allocation_date
    )
    SELECT p_company, new_payment,
           CASE WHEN p_role = 'accounts_payable' AND EXISTS (
               SELECT 1 FROM supplier_bills WHERE id = (item->>'target_id')::uuid
           ) THEN (item->>'target_id')::uuid END,
           CASE WHEN p_role = 'employee_reimbursements' THEN (item->>'target_id')::uuid END,
           CASE WHEN p_role = 'accounts_payable' AND EXISTS (
               SELECT 1 FROM party_openings WHERE id = (item->>'target_id')::uuid
           ) THEN (item->>'target_id')::uuid END,
           (item->>'amount')::numeric, p_date
    FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item;
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_payment', p_key, fingerprint, new_payment);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'supplier_payment_posted', 'success', p_actor, p_company, new_journal, 'supplier payment posted'
    );
    payment_id := new_payment;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_supplier_payment_in_vertical(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_amount numeric,
    p_reference text,
    p_description text,
    p_role text,
    p_allocations jsonb,
    p_vertical uuid
) RETURNS TABLE (payment_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_payment uuid;
    v_journal uuid;
    v_number text;
    v_found uuid;
BEGIN
    PERFORM require_active_vertical(p_company, p_vertical);
    PERFORM set_config('zoom.posting_vertical', COALESCE(p_vertical::text, ''), true);
    SELECT posted.payment_id, posted.journal_id, posted.document_number
    INTO v_payment, v_journal, v_number
    FROM post_supplier_payment(
        p_company, p_actor, p_key, p_organization, p_date, p_cash_account, p_amount,
        p_reference, p_description, p_role, p_allocations
    ) AS posted;
    PERFORM set_config('zoom.posting_vertical', '', true);
    SELECT payments.vertical_id INTO v_found FROM supplier_payments payments WHERE payments.id = v_payment;
    IF v_found IS DISTINCT FROM p_vertical THEN
        RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
    END IF;
    payment_id := v_payment;
    journal_id := v_journal;
    document_number := v_number;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION allocate_supplier_payment(
    p_company uuid,
    p_payment uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_allocations jsonb
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    entry supplier_payments%ROWTYPE;
    available numeric;
    element jsonb;
    target_id uuid;
    allocation_amount numeric;
    allocated_total numeric := 0;
    seen_ids uuid[] := ARRAY[]::uuid[];
    target_company uuid;
    target_party uuid;
    target_state text;
    target_settlement text;
    outstanding numeric;
BEGIN
    IF p_date IS NULL OR jsonb_array_length(COALESCE(p_allocations, '[]'::jsonb)) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'target_id', item->>'target_id',
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY item->>'target_id'), '[]'::jsonb)
    INTO normalized
    FROM jsonb_array_elements(p_allocations) AS item;
    fingerprint := p_payment::text || '|' || p_date::text || '|' || normalized::text;
    existing_document := purchase_take_idempotency(p_company, 'allocate_payment', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        RETURN existing_document;
    END IF;
    SELECT * INTO entry FROM supplier_payments
    WHERE id = p_payment AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'payment_reversed' USING ERRCODE = '23514';
    END IF;
    IF p_date < entry.payment_date THEN
        RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
    END IF;
    SELECT entry.amount - COALESCE(SUM(amount), 0) INTO available
    FROM supplier_payment_allocations
    WHERE payment_id = entry.id AND release_date IS NULL;
    FOR element IN
        SELECT item FROM jsonb_array_elements(p_allocations) AS item ORDER BY (item->>'target_id')
    LOOP
        target_id := (element->>'target_id')::uuid;
        allocation_amount := (element->>'amount')::numeric;
        IF allocation_amount IS NULL OR allocation_amount <= 0 OR scale(allocation_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF target_id = ANY(seen_ids) THEN
            RAISE EXCEPTION 'duplicate_invoice_allocation' USING ERRCODE = '23514';
        END IF;
        seen_ids := array_append(seen_ids, target_id);
        IF entry.liability_role = 'accounts_payable' THEN
            SELECT company_id, organization_id, state, total - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE bill_id = supplier_bills.id AND release_date IS NULL
            ), 0)
            INTO target_company, target_party, target_state, outstanding
            FROM supplier_bills WHERE id = target_id FOR UPDATE;
            IF target_company IS NULL THEN
                SELECT company_id, organization_id, 'posted', amount - COALESCE((
                    SELECT SUM(amount) FROM supplier_payment_allocations
                    WHERE opening_id = party_openings.id AND release_date IS NULL
                ), 0)
                INTO target_company, target_party, target_state, outstanding
                FROM party_openings
                WHERE id = target_id AND kind = 'payable' AND reversal_date IS NULL
                FOR UPDATE;
            END IF;
            IF target_state IS DISTINCT FROM 'posted' THEN
                RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
            END IF;
        ELSE
            SELECT company_id, organization_id, state, settlement, total - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE expense_id = direct_expenses.id AND release_date IS NULL
            ), 0)
            INTO target_company, target_party, target_state, target_settlement, outstanding
            FROM direct_expenses WHERE id = target_id FOR UPDATE;
            IF target_state IS DISTINCT FROM 'posted' OR target_settlement IS DISTINCT FROM 'employee' THEN
                RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
            END IF;
        END IF;
        IF target_company IS NULL OR target_company <> p_company OR target_party IS DISTINCT FROM entry.organization_id THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        IF allocation_amount > outstanding THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
        allocated_total := allocated_total + allocation_amount;
    END LOOP;
    IF allocated_total > available THEN
        RAISE EXCEPTION 'allocation_exceeds_receipt' USING ERRCODE = '23514';
    END IF;
    INSERT INTO supplier_payment_allocations (
        company_id, payment_id, bill_id, expense_id, opening_id, amount, allocation_date
    )
    SELECT p_company, entry.id,
           CASE WHEN entry.liability_role = 'accounts_payable' AND EXISTS (
               SELECT 1 FROM supplier_bills WHERE id = (item->>'target_id')::uuid
           ) THEN (item->>'target_id')::uuid END,
           CASE WHEN entry.liability_role = 'employee_reimbursements' THEN (item->>'target_id')::uuid END,
           CASE WHEN entry.liability_role = 'accounts_payable' AND EXISTS (
               SELECT 1 FROM party_openings WHERE id = (item->>'target_id')::uuid
           ) THEN (item->>'target_id')::uuid END,
           (item->>'amount')::numeric, p_date
    FROM jsonb_array_elements(p_allocations) AS item;
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'allocate_payment', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'supplier_payment_allocated', 'success', p_actor, p_company, entry.journal_id,
        'supplier payment allocated'
    );
    RETURN entry.id;
END;
$$;

CREATE FUNCTION reverse_supplier_payment(
    p_company uuid,
    p_payment uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_reason text
) RETURNS TABLE (payment_id uuid, journal_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry supplier_payments%ROWTYPE;
    reversal uuid;
    internal_key text;
BEGIN
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_payment::text || '|' || p_date::text || '|' || p_reason;
    existing_document := purchase_take_idempotency(p_company, 'reverse_payment', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        payment_id := existing_document;
        SELECT reversal_journal_id INTO journal_id FROM supplier_payments WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM supplier_payments
    WHERE id = p_payment AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'payment_reversed' USING ERRCODE = '23514';
    END IF;
    internal_key := 'rp' || replace(entry.id::text, '-', '');
    SELECT reversed.journal_id INTO reversal
    FROM reverse_journal(p_company, entry.journal_id, p_actor, internal_key, p_date, btrim(p_reason)) AS reversed;
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'reverse_payment', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'supplier_payment_reversed', 'success', p_actor, p_company, reversal, 'supplier payment reversed'
    );
    payment_id := entry.id;
    journal_id := reversal;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_party_opening(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_kind text,
    p_date date,
    p_due date,
    p_amount numeric,
    p_reference text,
    p_description text
) RETURNS TABLE (opening_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    party organizations%ROWTYPE;
    control_role text;
    control_account uuid;
    equity uuid;
    period_id uuid;
    assigned_kind text;
    assigned text;
    new_opening uuid;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    reference_text text;
    description_text text;
BEGIN
    IF p_kind NOT IN ('receivable', 'payable') THEN
        RAISE EXCEPTION 'opening_kind' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL OR p_due IS NULL OR p_due < p_date THEN
        RAISE EXCEPTION 'due_before_invoice' USING ERRCODE = '23514';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    fingerprint := p_organization::text || '|' || p_kind || '|' || p_date::text || '|' || p_due::text
        || '|' || sales_money_text(p_amount) || '|' || reference_text || '|' || description_text;
    existing_document := purchase_take_idempotency(p_company, 'post_party_opening', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        opening_id := existing_document;
        SELECT party_openings.journal_id, party_openings.document_number
        INTO journal_id, document_number
        FROM party_openings WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party FROM organizations
    WHERE id = p_organization AND company_id = p_company FOR SHARE;
    IF NOT FOUND OR NOT party.active THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF p_kind = 'receivable' AND NOT party.is_customer THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    IF p_kind = 'payable' AND NOT party.is_supplier THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    control_role := CASE p_kind WHEN 'receivable' THEN 'accounts_receivable' ELSE 'accounts_payable' END;
    assigned_kind := CASE p_kind WHEN 'receivable' THEN 'receivable_opening' ELSE 'payable_opening' END;
    SELECT account_id INTO control_account FROM control_accounts
    WHERE company_id = p_company AND role = control_role;
    SELECT account_id INTO equity FROM control_accounts
    WHERE company_id = p_company AND role = 'opening_balance_equity';
    IF control_account IS NULL OR equity IS NULL THEN
        RAISE EXCEPTION 'opening_equity_required' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM journals
        WHERE company_id = p_company AND source_kind = 'opening' AND state = 'posted'
          AND source_id = control_account
    ) THEN
        RAISE EXCEPTION 'opening_double_count' USING ERRCODE = '23514';
    END IF;
    assigned := allocate_document_number(p_company, assigned_kind);
    new_opening := gen_random_uuid();
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left('Party opening ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'party_opening', new_opening
    ) RETURNING id, version INTO new_journal, journal_version;
    IF p_kind = 'receivable' THEN
        INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
        VALUES
            (new_journal, 1, control_account, 'Opening receivable', p_amount, 0),
            (new_journal, 2, equity, 'Opening balance equity', 0, p_amount);
    ELSE
        INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
        VALUES
            (new_journal, 1, equity, 'Opening balance equity', p_amount, 0),
            (new_journal, 2, control_account, 'Opening payable', 0, p_amount);
    END IF;
    internal_key := 'po' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);
    INSERT INTO party_openings (
        id, company_id, organization_id, kind, document_date, due_date, amount, reference,
        description, document_number, journal_id, created_by
    ) VALUES (
        new_opening, p_company, p_organization, p_kind, p_date, p_due, p_amount, reference_text,
        description_text, assigned, new_journal, p_actor
    );
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_party_opening', p_key, fingerprint, new_opening);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'party_opening_posted', 'success', p_actor, p_company, new_journal, 'party opening posted'
    );
    opening_id := new_opening;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_party_opening_in_vertical(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_kind text,
    p_date date,
    p_due date,
    p_amount numeric,
    p_reference text,
    p_description text,
    p_vertical uuid
) RETURNS TABLE (opening_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_opening uuid;
    v_journal uuid;
    v_number text;
    v_found uuid;
BEGIN
    PERFORM require_active_vertical(p_company, p_vertical);
    PERFORM set_config('zoom.posting_vertical', COALESCE(p_vertical::text, ''), true);
    SELECT posted.opening_id, posted.journal_id, posted.document_number
    INTO v_opening, v_journal, v_number
    FROM post_party_opening(
        p_company, p_actor, p_key, p_organization, p_kind, p_date, p_due, p_amount,
        p_reference, p_description
    ) AS posted;
    PERFORM set_config('zoom.posting_vertical', '', true);
    SELECT openings.vertical_id INTO v_found FROM party_openings openings WHERE openings.id = v_opening;
    IF v_found IS DISTINCT FROM p_vertical THEN
        RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
    END IF;
    opening_id := v_opening;
    journal_id := v_journal;
    document_number := v_number;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION reject_mixed_openings() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.source_kind = 'opening' AND EXISTS (
        SELECT 1
        FROM control_accounts controls
        JOIN party_openings openings
          ON openings.company_id = controls.company_id
         AND openings.state = 'posted'
         AND (
            (controls.role = 'accounts_receivable' AND openings.kind = 'receivable')
            OR (controls.role = 'accounts_payable' AND openings.kind = 'payable')
         )
        WHERE controls.company_id = NEW.company_id
          AND controls.account_id = NEW.source_id
    ) THEN
        RAISE EXCEPTION 'opening_double_count' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER journals_reject_mixed_openings
BEFORE INSERT ON journals
FOR EACH ROW
EXECUTE FUNCTION reject_mixed_openings();

CREATE OR REPLACE FUNCTION journals_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.reversal_of_journal_id IS NOT NULL THEN
        NEW.vertical_id := (
            SELECT vertical_id FROM journals WHERE id = NEW.reversal_of_journal_id
        );
    ELSIF NEW.source_kind = 'sales_invoice' THEN
        NEW.vertical_id := (SELECT vertical_id FROM sales_invoices WHERE id = NEW.source_id);
    ELSIF NEW.source_kind = 'supplier_bill' THEN
        NEW.vertical_id := (SELECT vertical_id FROM supplier_bills WHERE id = NEW.source_id);
    ELSIF NEW.source_kind = 'direct_expense' THEN
        NEW.vertical_id := (SELECT vertical_id FROM direct_expenses WHERE id = NEW.source_id);
    ELSIF NEW.source_kind IN ('opening', 'customer_receipt', 'supplier_payment', 'party_opening') THEN
        NEW.vertical_id := posting_vertical();
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION protect_sales_journal_reversal() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    original_kind text;
BEGIN
    IF NEW.reversal_of_journal_id IS NULL OR NEW.state IS DISTINCT FROM 'posted' THEN
        RETURN NEW;
    END IF;
    SELECT source_kind INTO original_kind FROM journals WHERE id = NEW.reversal_of_journal_id;
    IF original_kind = 'sales_invoice' THEN
        RAISE EXCEPTION 'credit_note_required' USING ERRCODE = '23514';
    END IF;
    IF original_kind IN ('supplier_bill', 'direct_expense') THEN
        RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
    END IF;
    IF original_kind = 'customer_receipt' THEN
        UPDATE customer_receipts
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE receipt_allocations AS allocation
        SET release_date = NEW.accounting_date
        FROM customer_receipts AS receipt
        WHERE receipt.journal_id = NEW.reversal_of_journal_id
          AND allocation.receipt_id = receipt.id
          AND allocation.release_date IS NULL;
    END IF;
    IF original_kind = 'supplier_payment' THEN
        UPDATE supplier_payments
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE supplier_payment_allocations
        SET release_date = NEW.accounting_date
        WHERE payment_id IN (
            SELECT id FROM supplier_payments WHERE journal_id = NEW.reversal_of_journal_id
        ) AND release_date IS NULL;
    END IF;
    IF original_kind = 'party_opening' THEN
        UPDATE party_openings
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION receipt_allocations_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    receipt_vertical uuid;
    target_vertical uuid;
BEGIN
    SELECT vertical_id INTO receipt_vertical FROM customer_receipts WHERE id = NEW.receipt_id;
    IF NEW.invoice_id IS NOT NULL THEN
        SELECT vertical_id INTO target_vertical FROM sales_invoices WHERE id = NEW.invoice_id;
    ELSE
        SELECT vertical_id INTO target_vertical FROM party_openings WHERE id = NEW.opening_id;
    END IF;
    IF receipt_vertical IS DISTINCT FROM target_vertical THEN
        RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
    END IF;
    NEW.vertical_id := receipt_vertical;
    RETURN NEW;
END;
$$;

CREATE FUNCTION supplier_payment_allocations_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    payment_vertical uuid;
    target_vertical uuid;
BEGIN
    SELECT vertical_id INTO payment_vertical FROM supplier_payments WHERE id = NEW.payment_id;
    IF NEW.bill_id IS NOT NULL THEN
        SELECT vertical_id INTO target_vertical FROM supplier_bills WHERE id = NEW.bill_id;
    ELSIF NEW.expense_id IS NOT NULL THEN
        SELECT vertical_id INTO target_vertical FROM direct_expenses WHERE id = NEW.expense_id;
    ELSE
        SELECT vertical_id INTO target_vertical FROM party_openings WHERE id = NEW.opening_id;
    END IF;
    IF payment_vertical IS DISTINCT FROM target_vertical THEN
        RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
    END IF;
    NEW.vertical_id := payment_vertical;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_payment_allocations_assign_vertical
BEFORE INSERT ON supplier_payment_allocations
FOR EACH ROW
EXECUTE FUNCTION supplier_payment_allocations_assign_vertical();

CREATE FUNCTION supplier_payments_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_payments_assign_vertical
BEFORE INSERT ON supplier_payments
FOR EACH ROW
EXECUTE FUNCTION supplier_payments_assign_vertical();

CREATE FUNCTION party_openings_assign_vertical() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    RETURN NEW;
END;
$$;

CREATE TRIGGER party_openings_assign_vertical
BEFORE INSERT ON party_openings
FOR EACH ROW
EXECUTE FUNCTION party_openings_assign_vertical();

CREATE TRIGGER supplier_bills_lock_vertical
BEFORE UPDATE ON supplier_bills
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_after_draft();

CREATE TRIGGER direct_expenses_lock_vertical
BEFORE UPDATE ON direct_expenses
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_after_draft();

CREATE TRIGGER supplier_payments_lock_vertical
BEFORE UPDATE ON supplier_payments
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_always();

CREATE TRIGGER party_openings_lock_vertical
BEFORE UPDATE ON party_openings
FOR EACH ROW
EXECUTE FUNCTION lock_vertical_always();

REVOKE ALL ON FUNCTION purchase_take_idempotency(uuid, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION purchase_line_cost(numeric, numeric, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION assert_purchase_account(uuid, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_supplier_bill(uuid, uuid, uuid, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_direct_expense(uuid, uuid, uuid, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_supplier_payment(uuid, uuid, text, uuid, date, uuid, numeric, text, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_supplier_payment_in_vertical(uuid, uuid, text, uuid, date, uuid, numeric, text, text, text, jsonb, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION allocate_supplier_payment(uuid, uuid, uuid, text, date, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_supplier_payment(uuid, uuid, uuid, text, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_party_opening(uuid, uuid, text, uuid, text, date, date, numeric, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_party_opening_in_vertical(uuid, uuid, text, uuid, text, date, date, numeric, text, text, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION post_supplier_bill(uuid, uuid, uuid, text, bigint) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_direct_expense(uuid, uuid, uuid, text, bigint) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_supplier_payment_in_vertical(uuid, uuid, text, uuid, date, uuid, numeric, text, text, text, jsonb, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION allocate_supplier_payment(uuid, uuid, uuid, text, date, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION reverse_supplier_payment(uuid, uuid, uuid, text, date, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_party_opening_in_vertical(uuid, uuid, text, uuid, text, date, date, numeric, text, text, uuid) TO zoom_app;

REVOKE ALL ON TABLE
    supplier_bills, supplier_bill_lines, direct_expenses, direct_expense_lines,
    supplier_payments, supplier_payment_allocations, party_openings,
    document_attachments, purchase_idempotency_keys
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON supplier_bills, supplier_bill_lines, direct_expenses, direct_expense_lines, document_attachments TO zoom_app;
GRANT DELETE ON supplier_bill_lines, direct_expense_lines, document_attachments TO zoom_app;
GRANT SELECT ON supplier_payments, supplier_payment_allocations, party_openings, purchase_idempotency_keys TO zoom_app;
GRANT UPDATE (is_cash_equivalent) ON accounting_accounts TO zoom_app;
