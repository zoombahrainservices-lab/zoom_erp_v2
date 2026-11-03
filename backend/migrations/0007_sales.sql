-- Sales quotations, customer invoices, receipts, and allocations.
-- Quotations never post to the ledger. An issued invoice posts once through
-- post_journal. A receipt debits cash or bank and credits receivables for the
-- full amount, including any on-account remainder. Later allocation only
-- links that credit to invoices; it does not post cash or revenue again.
-- Opening receivables without a customer stay off the customer statement.

ALTER TABLE journals DROP CONSTRAINT journals_source_check;
ALTER TABLE journals
    ADD CONSTRAINT journals_source_check CHECK (
        source_kind IS NULL OR source_kind IN (
            'opening',
            'opening_reversed',
            'sales_invoice',
            'customer_receipt'
        )
    );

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
            'expense'
        )
    );

CREATE TABLE tax_codes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    name text NOT NULL,
    treatment text NOT NULL,
    rate numeric NOT NULL,
    output_account_id uuid REFERENCES accounting_accounts (id),
    active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, code),
    CONSTRAINT tax_codes_code_check CHECK (
        code = btrim(code) AND char_length(code) BETWEEN 1 AND 12
    ),
    CONSTRAINT tax_codes_name_check CHECK (char_length(btrim(name)) BETWEEN 1 AND 80),
    CONSTRAINT tax_codes_treatment_check CHECK (
        treatment IN ('standard', 'zero_rated', 'exempt', 'out_of_scope')
    ),
    CONSTRAINT tax_codes_rate_check CHECK (
        scale(rate) <= 3 AND rate = rate AND rate >= 0 AND rate <= 100
    )
);

CREATE FUNCTION tax_codes_guard() RETURNS trigger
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
        IF found_company IS NULL OR found_company IS DISTINCT FROM NEW.company_id THEN
            RAISE EXCEPTION 'cross_company_account' USING ERRCODE = '23514';
        END IF;
        IF found_type IS DISTINCT FROM 'liability' THEN
            RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
        END IF;
    ELSIF NEW.rate <> 0 OR NEW.output_account_id IS NOT NULL THEN
        RAISE EXCEPTION 'tax_treatment' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER tax_codes_guard
BEFORE INSERT OR UPDATE ON tax_codes
FOR EACH ROW
EXECUTE FUNCTION tax_codes_guard();

CREATE TABLE sales_quotations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    contact_id uuid REFERENCES organization_contacts (id) ON DELETE SET NULL,
    state text NOT NULL DEFAULT 'draft',
    version bigint NOT NULL DEFAULT 1,
    quotation_date date NOT NULL,
    valid_until date,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    operation_reference text NOT NULL DEFAULT '',
    document_number text,
    subtotal numeric NOT NULL,
    discount_total numeric NOT NULL,
    tax_total numeric NOT NULL,
    total numeric NOT NULL,
    customer_name text NOT NULL DEFAULT '',
    customer_address text NOT NULL DEFAULT '',
    customer_tax_identifier text NOT NULL DEFAULT '',
    contact_name text NOT NULL DEFAULT '',
    company_legal_name text NOT NULL DEFAULT '',
    company_address text NOT NULL DEFAULT '',
    company_tax_identifier text NOT NULL DEFAULT '',
    company_phone text NOT NULL DEFAULT '',
    company_email text NOT NULL DEFAULT '',
    converted_invoice_id uuid,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT sales_quotations_state_check CHECK (
        state IN ('draft', 'issued', 'accepted', 'cancelled', 'converted')
    ),
    CONSTRAINT sales_quotations_version_check CHECK (version > 0),
    CONSTRAINT sales_quotations_reference_check CHECK (char_length(reference) <= 40),
    CONSTRAINT sales_quotations_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT sales_quotations_operation_check CHECK (char_length(operation_reference) <= 80),
    CONSTRAINT sales_quotations_valid_check CHECK (
        valid_until IS NULL OR valid_until >= quotation_date
    ),
    CONSTRAINT sales_quotations_money_check CHECK (
        scale(subtotal) <= 3 AND scale(discount_total) <= 3
        AND scale(tax_total) <= 3 AND scale(total) <= 3
        AND subtotal >= 0 AND discount_total >= 0 AND tax_total >= 0 AND total >= 0
        AND subtotal = subtotal AND total = total
    )
);

CREATE UNIQUE INDEX sales_quotations_number_key
    ON sales_quotations (company_id, document_number)
    WHERE document_number IS NOT NULL;

CREATE INDEX sales_quotations_company_idx
    ON sales_quotations (company_id, created_at DESC, id DESC);

CREATE TABLE sales_quotation_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    quotation_id uuid NOT NULL REFERENCES sales_quotations (id) ON DELETE CASCADE,
    line_number integer NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    unit_price numeric NOT NULL,
    discount_kind text NOT NULL,
    discount_value numeric NOT NULL,
    tax_code_id uuid NOT NULL REFERENCES tax_codes (id),
    extended_amount numeric NOT NULL,
    discount_amount numeric NOT NULL,
    net_amount numeric NOT NULL,
    tax_amount numeric NOT NULL,
    line_total numeric NOT NULL,
    UNIQUE (quotation_id, line_number),
    CONSTRAINT sales_quotation_lines_number_check CHECK (line_number > 0),
    CONSTRAINT sales_quotation_lines_description_check CHECK (
        char_length(btrim(description)) BETWEEN 1 AND 200
    ),
    CONSTRAINT sales_quotation_lines_discount_kind_check CHECK (
        discount_kind IN ('percent', 'amount')
    ),
    CONSTRAINT sales_quotation_lines_quantity_check CHECK (
        quantity > 0 AND scale(quantity) <= 4 AND quantity <= 999999999999.9999
    ),
    CONSTRAINT sales_quotation_lines_price_check CHECK (
        unit_price >= 0 AND scale(unit_price) <= 3 AND unit_price <= 99999999999999999.999
    ),
    CONSTRAINT sales_quotation_lines_money_check CHECK (
        scale(extended_amount) <= 3 AND scale(discount_amount) <= 3
        AND scale(net_amount) <= 3 AND scale(tax_amount) <= 3 AND scale(line_total) <= 3
        AND extended_amount >= 0 AND discount_amount >= 0 AND net_amount >= 0
        AND tax_amount >= 0 AND line_total >= 0
    )
);

CREATE TABLE sales_invoices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    contact_id uuid REFERENCES organization_contacts (id) ON DELETE SET NULL,
    source_quotation_id uuid REFERENCES sales_quotations (id),
    state text NOT NULL DEFAULT 'draft',
    version bigint NOT NULL DEFAULT 1,
    invoice_date date NOT NULL,
    due_date date NOT NULL,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    operation_reference text NOT NULL DEFAULT '',
    document_number text,
    subtotal numeric NOT NULL,
    discount_total numeric NOT NULL,
    tax_total numeric NOT NULL,
    total numeric NOT NULL,
    customer_name text NOT NULL DEFAULT '',
    customer_address text NOT NULL DEFAULT '',
    customer_tax_identifier text NOT NULL DEFAULT '',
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
    CONSTRAINT sales_invoices_state_check CHECK (state IN ('draft', 'issued', 'cancelled')),
    CONSTRAINT sales_invoices_version_check CHECK (version > 0),
    CONSTRAINT sales_invoices_due_check CHECK (due_date >= invoice_date),
    CONSTRAINT sales_invoices_reference_check CHECK (char_length(reference) <= 40),
    CONSTRAINT sales_invoices_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT sales_invoices_operation_check CHECK (char_length(operation_reference) <= 80),
    CONSTRAINT sales_invoices_issued_shape_check CHECK (
        (state = 'issued' AND document_number IS NOT NULL AND journal_id IS NOT NULL)
        OR (state <> 'issued' AND document_number IS NULL AND journal_id IS NULL)
    ),
    CONSTRAINT sales_invoices_money_check CHECK (
        scale(subtotal) <= 3 AND scale(discount_total) <= 3
        AND scale(tax_total) <= 3 AND scale(total) <= 3
        AND subtotal >= 0 AND discount_total >= 0 AND tax_total >= 0 AND total > 0
        AND subtotal = subtotal AND total = total
    )
);

CREATE UNIQUE INDEX sales_invoices_number_key
    ON sales_invoices (company_id, document_number)
    WHERE document_number IS NOT NULL;

CREATE UNIQUE INDEX sales_invoices_one_quotation
    ON sales_invoices (source_quotation_id)
    WHERE source_quotation_id IS NOT NULL;

CREATE INDEX sales_invoices_company_idx
    ON sales_invoices (company_id, invoice_date DESC, id DESC);

CREATE INDEX sales_invoices_customer_idx
    ON sales_invoices (company_id, organization_id, invoice_date, id);

ALTER TABLE sales_quotations
    ADD CONSTRAINT sales_quotations_converted_invoice_fkey
    FOREIGN KEY (converted_invoice_id) REFERENCES sales_invoices (id);

CREATE TABLE sales_invoice_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id uuid NOT NULL REFERENCES sales_invoices (id) ON DELETE CASCADE,
    line_number integer NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    unit_price numeric NOT NULL,
    discount_kind text NOT NULL,
    discount_value numeric NOT NULL,
    tax_code_id uuid NOT NULL REFERENCES tax_codes (id),
    revenue_account_id uuid REFERENCES accounting_accounts (id),
    extended_amount numeric NOT NULL,
    discount_amount numeric NOT NULL,
    net_amount numeric NOT NULL,
    tax_amount numeric NOT NULL,
    line_total numeric NOT NULL,
    tax_code text,
    tax_name text,
    tax_treatment text,
    tax_rate numeric,
    output_account_id uuid,
    UNIQUE (invoice_id, line_number),
    CONSTRAINT sales_invoice_lines_number_check CHECK (line_number > 0),
    CONSTRAINT sales_invoice_lines_description_check CHECK (
        char_length(btrim(description)) BETWEEN 1 AND 200
    ),
    CONSTRAINT sales_invoice_lines_discount_kind_check CHECK (
        discount_kind IN ('percent', 'amount')
    ),
    CONSTRAINT sales_invoice_lines_quantity_check CHECK (
        quantity > 0 AND scale(quantity) <= 4 AND quantity <= 999999999999.9999
    ),
    CONSTRAINT sales_invoice_lines_price_check CHECK (
        unit_price >= 0 AND scale(unit_price) <= 3 AND unit_price <= 99999999999999999.999
    ),
    CONSTRAINT sales_invoice_lines_money_check CHECK (
        scale(extended_amount) <= 3 AND scale(discount_amount) <= 3
        AND scale(net_amount) <= 3 AND scale(tax_amount) <= 3 AND scale(line_total) <= 3
        AND extended_amount >= 0 AND discount_amount >= 0 AND net_amount >= 0
        AND tax_amount >= 0 AND line_total >= 0
    )
);

CREATE TABLE customer_receipts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    receipt_date date NOT NULL,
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
    customer_name text NOT NULL,
    customer_address text NOT NULL DEFAULT '',
    customer_tax_identifier text NOT NULL DEFAULT '',
    company_legal_name text NOT NULL DEFAULT '',
    company_address text NOT NULL DEFAULT '',
    company_tax_identifier text NOT NULL DEFAULT '',
    company_phone text NOT NULL DEFAULT '',
    company_email text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT customer_receipts_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT customer_receipts_reference_check CHECK (char_length(reference) <= 80),
    CONSTRAINT customer_receipts_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT customer_receipts_reason_check CHECK (
        reversal_reason IS NULL OR char_length(reversal_reason) <= 200
    ),
    CONSTRAINT customer_receipts_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999 AND amount = amount
    ),
    CONSTRAINT customer_receipts_reversal_shape_check CHECK (
        (
            state = 'posted'
            AND reversal_journal_id IS NULL
            AND reversal_date IS NULL
        )
        OR (
            state = 'reversed'
            AND reversal_journal_id IS NOT NULL
            AND reversal_date IS NOT NULL
        )
    )
);

CREATE UNIQUE INDEX customer_receipts_number_key
    ON customer_receipts (company_id, document_number);

CREATE INDEX customer_receipts_customer_idx
    ON customer_receipts (company_id, organization_id, receipt_date, id);

CREATE TABLE receipt_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    receipt_id uuid NOT NULL REFERENCES customer_receipts (id) ON DELETE CASCADE,
    invoice_id uuid NOT NULL REFERENCES sales_invoices (id),
    amount numeric NOT NULL,
    allocation_date date NOT NULL,
    release_date date,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT receipt_allocations_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999 AND amount = amount
    )
);

CREATE INDEX receipt_allocations_invoice_idx ON receipt_allocations (invoice_id);
CREATE INDEX receipt_allocations_receipt_idx ON receipt_allocations (receipt_id);

CREATE TABLE sales_idempotency_keys (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    action text NOT NULL,
    idempotency_key text NOT NULL,
    request_fingerprint text NOT NULL,
    document_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, action, idempotency_key),
    CONSTRAINT sales_idempotency_action_check CHECK (
        action IN (
            'issue_quotation',
            'convert_quotation',
            'issue_invoice',
            'post_receipt',
            'allocate_receipt',
            'reverse_receipt'
        )
    ),
    CONSTRAINT sales_idempotency_key_length CHECK (char_length(idempotency_key) BETWEEN 8 AND 80)
);

CREATE FUNCTION sales_quotations_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.state <> 'draft' AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'quotation_locked' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.state <> 'draft' AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'quotation_locked' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    IF current_user = 'zoom_migrator' THEN
        RETURN NEW;
    END IF;
    IF OLD.state IN ('converted', 'cancelled') THEN
        RAISE EXCEPTION 'quotation_locked' USING ERRCODE = '23514';
    END IF;
    IF OLD.state = 'draft' THEN
        IF NEW.state NOT IN ('draft', 'cancelled') THEN
            RAISE EXCEPTION 'quotation_state' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
       OR NEW.contact_id IS DISTINCT FROM OLD.contact_id
       OR NEW.quotation_date IS DISTINCT FROM OLD.quotation_date
       OR NEW.valid_until IS DISTINCT FROM OLD.valid_until
       OR NEW.reference IS DISTINCT FROM OLD.reference
       OR NEW.description IS DISTINCT FROM OLD.description
       OR NEW.operation_reference IS DISTINCT FROM OLD.operation_reference
       OR NEW.document_number IS DISTINCT FROM OLD.document_number
       OR NEW.subtotal IS DISTINCT FROM OLD.subtotal
       OR NEW.discount_total IS DISTINCT FROM OLD.discount_total
       OR NEW.tax_total IS DISTINCT FROM OLD.tax_total
       OR NEW.total IS DISTINCT FROM OLD.total
       OR NEW.customer_name IS DISTINCT FROM OLD.customer_name
       OR NEW.customer_address IS DISTINCT FROM OLD.customer_address
       OR NEW.customer_tax_identifier IS DISTINCT FROM OLD.customer_tax_identifier
       OR NEW.contact_name IS DISTINCT FROM OLD.contact_name
       OR NEW.company_legal_name IS DISTINCT FROM OLD.company_legal_name
       OR NEW.company_address IS DISTINCT FROM OLD.company_address
       OR NEW.company_tax_identifier IS DISTINCT FROM OLD.company_tax_identifier
       OR NEW.company_phone IS DISTINCT FROM OLD.company_phone
       OR NEW.company_email IS DISTINCT FROM OLD.company_email
       OR NEW.converted_invoice_id IS DISTINCT FROM OLD.converted_invoice_id
       OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
    THEN
        RAISE EXCEPTION 'quotation_locked' USING ERRCODE = '23514';
    END IF;
    IF NOT (
        (OLD.state = 'issued' AND NEW.state IN ('accepted', 'cancelled'))
        OR (OLD.state = 'accepted' AND NEW.state = 'cancelled')
    ) THEN
        RAISE EXCEPTION 'quotation_state' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_quotations_guard
BEFORE INSERT OR UPDATE OR DELETE ON sales_quotations
FOR EACH ROW
EXECUTE FUNCTION sales_quotations_guard();

CREATE FUNCTION sales_quotation_lines_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    parent_state text;
    parent_id uuid;
BEGIN
    parent_id := COALESCE(NEW.quotation_id, OLD.quotation_id);
    SELECT state INTO parent_state FROM sales_quotations WHERE id = parent_id;
    IF parent_state IS DISTINCT FROM 'draft' AND current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'quotation_locked' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_quotation_lines_guard
BEFORE INSERT OR UPDATE OR DELETE ON sales_quotation_lines
FOR EACH ROW
EXECUTE FUNCTION sales_quotation_lines_guard();

CREATE FUNCTION sales_invoices_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.state <> 'draft' AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'credit_note_required' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF current_user = 'zoom_migrator' THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'INSERT' AND NEW.state <> 'draft' THEN
        RAISE EXCEPTION 'invoice_issue_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.state <> 'draft' THEN
        RAISE EXCEPTION 'credit_note_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.state NOT IN ('draft', 'cancelled') THEN
        RAISE EXCEPTION 'invoice_issue_required' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_invoices_guard
BEFORE INSERT OR UPDATE OR DELETE ON sales_invoices
FOR EACH ROW
EXECUTE FUNCTION sales_invoices_guard();

CREATE FUNCTION sales_invoice_lines_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    parent_state text;
    parent_id uuid;
BEGIN
    parent_id := COALESCE(NEW.invoice_id, OLD.invoice_id);
    SELECT state INTO parent_state FROM sales_invoices WHERE id = parent_id;
    IF parent_state IS DISTINCT FROM 'draft' AND current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'credit_note_required' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_invoice_lines_guard
BEFORE INSERT OR UPDATE OR DELETE ON sales_invoice_lines
FOR EACH ROW
EXECUTE FUNCTION sales_invoice_lines_guard();

CREATE FUNCTION customer_receipts_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'receipt_locked' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_receipts_guard
BEFORE INSERT OR UPDATE OR DELETE ON customer_receipts
FOR EACH ROW
EXECUTE FUNCTION customer_receipts_guard();

CREATE FUNCTION receipt_allocations_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'receipt_locked' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER receipt_allocations_guard
BEFORE INSERT OR UPDATE OR DELETE ON receipt_allocations
FOR EACH ROW
EXECUTE FUNCTION receipt_allocations_guard();

CREATE FUNCTION protect_sales_journal_reversal() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    original_kind text;
BEGIN
    IF NEW.reversal_of_journal_id IS NULL OR NEW.state IS DISTINCT FROM 'posted' THEN
        RETURN NEW;
    END IF;
    SELECT source_kind INTO original_kind
    FROM journals
    WHERE id = NEW.reversal_of_journal_id;
    IF original_kind = 'sales_invoice' THEN
        RAISE EXCEPTION 'credit_note_required' USING ERRCODE = '23514';
    END IF;
    IF original_kind = 'customer_receipt' THEN
        UPDATE customer_receipts
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id
          AND state = 'posted';
        UPDATE receipt_allocations AS allocation
        SET release_date = NEW.accounting_date
        FROM customer_receipts AS receipt
        WHERE receipt.journal_id = NEW.reversal_of_journal_id
          AND allocation.receipt_id = receipt.id
          AND allocation.release_date IS NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER protect_sales_journal_reversal
AFTER INSERT ON journals
FOR EACH ROW
EXECUTE FUNCTION protect_sales_journal_reversal();

CREATE FUNCTION sales_line_amounts(
    p_quantity numeric,
    p_unit_price numeric,
    p_discount_kind text,
    p_discount_value numeric,
    p_tax_rate numeric
) RETURNS TABLE (
    extended_amount numeric,
    discount_amount numeric,
    net_amount numeric,
    tax_amount numeric,
    line_total numeric
)
LANGUAGE sql
IMMUTABLE
AS $$
    WITH priced AS (
        SELECT round(p_quantity * p_unit_price, 3) AS extended_amount
    ),
    discounted AS (
        SELECT
            extended_amount,
            CASE p_discount_kind
                WHEN 'percent' THEN round(extended_amount * p_discount_value / 100, 3)
                WHEN 'amount' THEN p_discount_value
            END AS discount_amount
        FROM priced
    )
    SELECT
        extended_amount,
        discount_amount,
        extended_amount - discount_amount,
        round((extended_amount - discount_amount) * p_tax_rate / 100, 3),
        (extended_amount - discount_amount)
            + round((extended_amount - discount_amount) * p_tax_rate / 100, 3)
    FROM discounted;
$$;

CREATE FUNCTION sales_take_idempotency(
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
    FROM sales_idempotency_keys
    WHERE company_id = p_company
      AND action = p_action
      AND idempotency_key = p_key;
    IF FOUND THEN
        IF existing_fingerprint IS DISTINCT FROM p_fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        RETURN existing_document;
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION issue_sales_quotation(
    p_company uuid,
    p_quotation uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (quotation_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry sales_quotations%ROWTYPE;
    party organizations%ROWTYPE;
    contact_label text;
    profile accounting_settings%ROWTYPE;
    assigned text;
BEGIN
    fingerprint := p_quotation::text || '|' || p_version::text;
    existing_document := sales_take_idempotency(p_company, 'issue_quotation', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        quotation_id := existing_document;
        SELECT sales_quotations.document_number INTO document_number
        FROM sales_quotations
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry
    FROM sales_quotations
    WHERE id = p_quotation AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'draft' THEN
        RAISE EXCEPTION 'quotation_locked' USING ERRCODE = '23514';
    END IF;
    IF entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'stale_version' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM sales_quotation_lines WHERE quotation_id = entry.id) THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO party
    FROM organizations
    WHERE id = entry.organization_id AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND OR NOT party.is_customer OR NOT party.active THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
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
    SELECT * INTO profile FROM accounting_settings WHERE company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;

    assigned := allocate_document_number(p_company, 'quotation');
    UPDATE sales_quotations
    SET state = 'issued',
        document_number = assigned,
        customer_name = party.name,
        customer_address = party.billing_address,
        customer_tax_identifier = party.tax_identifier,
        contact_name = contact_label,
        company_legal_name = profile.legal_name,
        company_address = profile.address,
        company_tax_identifier = profile.tax_identifier,
        company_phone = profile.phone,
        company_email = profile.email,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'issue_quotation', p_key, fingerprint, entry.id
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, detail
    ) VALUES (
        'quotation_issued', 'success', p_actor, p_company, 'quotation issued'
    );
    quotation_id := entry.id;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION convert_sales_quotation(
    p_company uuid,
    p_quotation uuid,
    p_actor uuid,
    p_key text,
    p_invoice_date date,
    p_due_date date,
    p_revenue uuid
) RETURNS TABLE (invoice_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry sales_quotations%ROWTYPE;
    account_company uuid;
    account_type text;
    account_active boolean;
    new_id uuid;
BEGIN
    IF p_invoice_date IS NULL OR p_due_date IS NULL OR p_due_date < p_invoice_date THEN
        RAISE EXCEPTION 'due_before_invoice' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_quotation::text || '|' || p_invoice_date::text || '|' || p_due_date::text
        || '|' || COALESCE(p_revenue::text, '');
    existing_document := sales_take_idempotency(p_company, 'convert_quotation', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        invoice_id := existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry
    FROM sales_quotations
    WHERE id = p_quotation AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state = 'converted' THEN
        RAISE EXCEPTION 'quotation_already_converted' USING ERRCODE = '23514';
    END IF;
    IF entry.state NOT IN ('issued', 'accepted') THEN
        RAISE EXCEPTION 'quotation_not_convertible' USING ERRCODE = '23514';
    END IF;
    IF p_revenue IS NOT NULL THEN
        SELECT company_id, account_type, active
        INTO account_company, account_type, account_active
        FROM accounting_accounts
        WHERE id = p_revenue
        FOR UPDATE;
        IF account_company IS NULL OR account_company <> p_company OR account_type <> 'income' OR NOT account_active THEN
            RAISE EXCEPTION 'revenue_account' USING ERRCODE = '23514';
        END IF;
    END IF;

    INSERT INTO sales_invoices (
        company_id, organization_id, contact_id, source_quotation_id, state,
        invoice_date, due_date, reference, description, operation_reference,
        subtotal, discount_total, tax_total, total,
        customer_name, customer_address, customer_tax_identifier, contact_name,
        created_by
    ) VALUES (
        p_company, entry.organization_id, entry.contact_id, entry.id, 'draft',
        p_invoice_date, p_due_date, entry.reference, entry.description, entry.operation_reference,
        entry.subtotal, entry.discount_total, entry.tax_total, entry.total,
        entry.customer_name, entry.customer_address, entry.customer_tax_identifier, entry.contact_name,
        p_actor
    ) RETURNING id INTO new_id;

    INSERT INTO sales_invoice_lines (
        invoice_id, line_number, description, quantity, unit_price, discount_kind,
        discount_value, tax_code_id, revenue_account_id, extended_amount, discount_amount,
        net_amount, tax_amount, line_total
    )
    SELECT
        new_id, line_number, description, quantity, unit_price, discount_kind,
        discount_value, tax_code_id, p_revenue, extended_amount, discount_amount,
        net_amount, tax_amount, line_total
    FROM sales_quotation_lines
    WHERE quotation_id = entry.id
    ORDER BY line_number;

    UPDATE sales_quotations
    SET state = 'converted',
        converted_invoice_id = new_id,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'convert_quotation', p_key, fingerprint, new_id
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, detail
    ) VALUES (
        'quotation_converted', 'success', p_actor, p_company, 'quotation converted'
    );
    invoice_id := new_id;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION issue_sales_invoice(
    p_company uuid,
    p_invoice uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (invoice_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry sales_invoices%ROWTYPE;
    party organizations%ROWTYPE;
    contact_label text;
    profile accounting_settings%ROWTYPE;
    line sales_invoice_lines%ROWTYPE;
    amounts record;
    tax tax_codes%ROWTYPE;
    account_company uuid;
    account_type text;
    account_active boolean;
    receivable uuid;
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
    fingerprint := p_invoice::text || '|' || p_version::text;
    existing_document := sales_take_idempotency(p_company, 'issue_invoice', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        invoice_id := existing_document;
        SELECT sales_invoices.journal_id, sales_invoices.document_number
        INTO journal_id, document_number
        FROM sales_invoices
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry
    FROM sales_invoices
    WHERE id = p_invoice AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'draft' THEN
        RAISE EXCEPTION 'invoice_not_draft' USING ERRCODE = '23514';
    END IF;
    IF entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'stale_version' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company
      AND state = 'open'
      AND entry.invoice_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO party
    FROM organizations
    WHERE id = entry.organization_id AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND OR NOT party.is_customer OR NOT party.active THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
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

    SELECT account_id INTO receivable
    FROM control_accounts
    WHERE company_id = p_company AND role = 'accounts_receivable'
    FOR UPDATE;
    IF receivable IS NULL THEN
        RAISE EXCEPTION 'receivable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, active INTO account_company, account_active
    FROM accounting_accounts
    WHERE id = receivable
    FOR UPDATE;
    IF account_company IS DISTINCT FROM p_company OR NOT account_active THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM sales_invoice_lines WHERE invoice_id = entry.id) THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;

    FOR line IN
        SELECT * FROM sales_invoice_lines
        WHERE invoice_id = entry.id
        ORDER BY line_number
        FOR UPDATE
    LOOP
        IF line.revenue_account_id IS NULL THEN
            RAISE EXCEPTION 'revenue_account' USING ERRCODE = '23514';
        END IF;
        SELECT company_id, account_type, active
        INTO account_company, account_type, account_active
        FROM accounting_accounts
        WHERE id = line.revenue_account_id
        FOR UPDATE;
        IF account_company IS NULL OR account_company <> p_company OR account_type <> 'income' OR NOT account_active THEN
            RAISE EXCEPTION 'revenue_account' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO tax FROM tax_codes WHERE id = line.tax_code_id FOR UPDATE;
        IF NOT FOUND OR tax.company_id <> p_company OR NOT tax.active THEN
            RAISE EXCEPTION 'tax_code_inactive' USING ERRCODE = '23514';
        END IF;
        IF tax.treatment = 'standard' AND tax.output_account_id IS NULL THEN
            RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
        END IF;
        IF tax.output_account_id IS NOT NULL THEN
            SELECT company_id, account_type, active
            INTO account_company, account_type, account_active
            FROM accounting_accounts
            WHERE id = tax.output_account_id
            FOR UPDATE;
            IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'liability' OR NOT account_active THEN
                RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
            END IF;
        END IF;
        SELECT * INTO amounts
        FROM sales_line_amounts(
            line.quantity, line.unit_price, line.discount_kind, line.discount_value, tax.rate
        );
        IF amounts.extended_amount IS DISTINCT FROM line.extended_amount
           OR amounts.discount_amount IS DISTINCT FROM line.discount_amount
           OR amounts.net_amount IS DISTINCT FROM line.net_amount
           OR amounts.tax_amount IS DISTINCT FROM line.tax_amount
           OR amounts.line_total IS DISTINCT FROM line.line_total
           OR amounts.discount_amount > amounts.extended_amount
        THEN
            RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
        END IF;
        UPDATE sales_invoice_lines
        SET tax_code = tax.code,
            tax_name = tax.name,
            tax_treatment = tax.treatment,
            tax_rate = tax.rate,
            output_account_id = tax.output_account_id
        WHERE id = line.id;
    END LOOP;

    SELECT COALESCE(SUM(extended_amount), 0), COALESCE(SUM(discount_amount), 0),
           COALESCE(SUM(tax_amount), 0), COALESCE(SUM(line_total), 0)
    INTO header_subtotal, header_discount, header_tax, header_total
    FROM sales_invoice_lines
    WHERE invoice_id = entry.id;
    IF header_total <= 0
       OR header_subtotal IS DISTINCT FROM entry.subtotal
       OR header_discount IS DISTINCT FROM entry.discount_total
       OR header_tax IS DISTINCT FROM entry.tax_total
       OR header_total IS DISTINCT FROM entry.total
    THEN
        RAISE EXCEPTION 'amounts_changed' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO profile FROM accounting_settings WHERE company_id = p_company;
    assigned := allocate_document_number(p_company, 'invoice');

    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company,
        entry.invoice_date,
        left('Sales invoice ' || assigned, 200),
        left(assigned, 40),
        'draft',
        p_actor,
        'sales_invoice',
        entry.id
    ) RETURNING id, version INTO new_journal, journal_version;

    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id, line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, receivable AS account_id, 'Customer receivables'::text AS line_description,
               header_total AS debit, 0::numeric AS credit
        UNION ALL
        SELECT 1, revenue_account_id, 'Sales revenue', 0::numeric, SUM(net_amount)
        FROM sales_invoice_lines
        WHERE invoice_id = entry.id AND net_amount > 0
        GROUP BY revenue_account_id
        UNION ALL
        SELECT 2, output_account_id, 'Output VAT', 0::numeric, SUM(tax_amount)
        FROM sales_invoice_lines
        WHERE invoice_id = entry.id AND tax_amount > 0
        GROUP BY output_account_id
    ) AS posted_lines;

    internal_key := 'si' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);

    UPDATE sales_invoices
    SET state = 'issued',
        document_number = assigned,
        journal_id = new_journal,
        customer_name = party.name,
        customer_address = party.billing_address,
        customer_tax_identifier = party.tax_identifier,
        contact_name = contact_label,
        company_legal_name = profile.legal_name,
        company_address = profile.address,
        company_tax_identifier = profile.tax_identifier,
        company_phone = profile.phone,
        company_email = profile.email,
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'issue_invoice', p_key, fingerprint, entry.id
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'sales_invoice_issued', 'success', p_actor, p_company, new_journal, 'sales invoice issued'
    );
    invoice_id := entry.id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION sales_money_text(p_amount numeric) RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT trim(to_char(p_amount, '99999999999999990.000'));
$$;

CREATE FUNCTION post_customer_receipt(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_amount numeric,
    p_reference text,
    p_description text,
    p_allocations jsonb
) RETURNS TABLE (receipt_id uuid, journal_id uuid, document_number text)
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
    profile accounting_settings%ROWTYPE;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    receivable uuid;
    period_id uuid;
    element jsonb;
    invoice_uuid uuid;
    allocation_amount numeric;
    allocated_total numeric := 0;
    seen_ids uuid[] := ARRAY[]::uuid[];
    invoice_customer uuid;
    invoice_state text;
    invoice_company uuid;
    outstanding numeric;
    assigned text;
    new_journal uuid;
    journal_version bigint;
    internal_key text;
    new_receipt uuid;
    reference_text text;
    description_text text;
BEGIN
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
        'invoice_id', item->>'invoice_id',
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY item->>'invoice_id'), '[]'::jsonb)
    INTO normalized
    FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item;
    fingerprint := p_organization::text || '|' || p_date::text || '|' || p_cash_account::text
        || '|' || sales_money_text(p_amount) || '|' || reference_text || '|' || description_text
        || '|' || normalized::text;
    existing_document := sales_take_idempotency(p_company, 'post_receipt', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        receipt_id := existing_document;
        SELECT customer_receipts.journal_id, customer_receipts.document_number
        INTO journal_id, document_number
        FROM customer_receipts
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO party
    FROM organizations
    WHERE id = p_organization AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND OR NOT party.is_customer OR NOT party.active THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO receivable
    FROM control_accounts
    WHERE company_id = p_company AND role = 'accounts_receivable'
    FOR UPDATE;
    IF receivable IS NULL THEN
        RAISE EXCEPTION 'receivable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, account_type, active
    INTO cash_company, cash_type, cash_active
    FROM accounting_accounts
    WHERE id = p_cash_account
    FOR UPDATE;
    IF cash_company IS NULL OR cash_company <> p_company OR cash_type <> 'asset'
       OR NOT cash_active OR p_cash_account = receivable THEN
        RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
    END IF;

    FOR element IN
        SELECT item FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item
        ORDER BY (item->>'invoice_id')
    LOOP
        invoice_uuid := (element->>'invoice_id')::uuid;
        allocation_amount := (element->>'amount')::numeric;
        IF allocation_amount IS NULL OR allocation_amount <= 0 OR scale(allocation_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF invoice_uuid = ANY(seen_ids) THEN
            RAISE EXCEPTION 'duplicate_invoice_allocation' USING ERRCODE = '23514';
        END IF;
        seen_ids := array_append(seen_ids, invoice_uuid);
        SELECT company_id, organization_id, state,
               total - COALESCE((
                   SELECT SUM(amount) FROM receipt_allocations
                   WHERE invoice_id = sales_invoices.id AND release_date IS NULL
               ), 0)
        INTO invoice_company, invoice_customer, invoice_state, outstanding
        FROM sales_invoices
        WHERE id = invoice_uuid
        FOR UPDATE;
        IF invoice_company IS NULL OR invoice_company <> p_company THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        IF invoice_state IS DISTINCT FROM 'issued' THEN
            RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
        END IF;
        IF invoice_customer IS DISTINCT FROM p_organization THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        IF allocation_amount > outstanding THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
        allocated_total := allocated_total + allocation_amount;
    END LOOP;
    IF allocated_total > p_amount THEN
        RAISE EXCEPTION 'allocation_exceeds_receipt' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO profile FROM accounting_settings WHERE company_id = p_company;
    assigned := allocate_document_number(p_company, 'receipt');
    new_receipt := gen_random_uuid();
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company,
        p_date,
        left('Customer receipt ' || assigned, 200),
        left(assigned, 40),
        'draft',
        p_actor,
        'customer_receipt',
        new_receipt
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_journal, 1, p_cash_account, 'Customer receipt', p_amount, 0),
        (new_journal, 2, receivable, 'Customer receivables', 0, p_amount);
    internal_key := 'cr' || replace(new_journal::text, '-', '');
    PERFORM post_journal(p_company, new_journal, p_actor, internal_key, journal_version);

    INSERT INTO customer_receipts (
        id, company_id, organization_id, receipt_date, cash_account_id, amount, reference,
        description, document_number, state, journal_id, customer_name, customer_address,
        customer_tax_identifier, company_legal_name, company_address, company_tax_identifier,
        company_phone, company_email, created_by
    ) VALUES (
        new_receipt, p_company, p_organization, p_date, p_cash_account, p_amount, reference_text,
        description_text, assigned, 'posted', new_journal, party.name, party.billing_address,
        party.tax_identifier, profile.legal_name, profile.address, profile.tax_identifier,
        profile.phone, profile.email, p_actor
    );
    INSERT INTO receipt_allocations (
        company_id, receipt_id, invoice_id, amount, allocation_date
    )
    SELECT p_company, new_receipt, (item->>'invoice_id')::uuid, (item->>'amount')::numeric, p_date
    FROM jsonb_array_elements(COALESCE(p_allocations, '[]'::jsonb)) AS item;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'post_receipt', p_key, fingerprint, new_receipt
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'customer_receipt_posted', 'success', p_actor, p_company, new_journal, 'customer receipt posted'
    );
    receipt_id := new_receipt;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION allocate_customer_receipt(
    p_company uuid,
    p_receipt uuid,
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
    entry customer_receipts%ROWTYPE;
    available numeric;
    element jsonb;
    invoice_uuid uuid;
    allocation_amount numeric;
    allocated_total numeric := 0;
    seen_ids uuid[] := ARRAY[]::uuid[];
    invoice_customer uuid;
    invoice_state text;
    invoice_company uuid;
    outstanding numeric;
BEGIN
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF jsonb_array_length(COALESCE(p_allocations, '[]'::jsonb)) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'invoice_id', item->>'invoice_id',
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY item->>'invoice_id'), '[]'::jsonb)
    INTO normalized
    FROM jsonb_array_elements(p_allocations) AS item;
    fingerprint := p_receipt::text || '|' || p_date::text || '|' || normalized::text;
    existing_document := sales_take_idempotency(p_company, 'allocate_receipt', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        RETURN existing_document;
    END IF;

    SELECT * INTO entry
    FROM customer_receipts
    WHERE id = p_receipt AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'receipt_reversed' USING ERRCODE = '23514';
    END IF;
    IF p_date < entry.receipt_date THEN
        RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
    END IF;
    SELECT entry.amount - COALESCE(SUM(amount), 0)
    INTO available
    FROM receipt_allocations
    WHERE receipt_id = entry.id AND release_date IS NULL;
    FOR element IN
        SELECT item FROM jsonb_array_elements(p_allocations) AS item
        ORDER BY (item->>'invoice_id')
    LOOP
        invoice_uuid := (element->>'invoice_id')::uuid;
        allocation_amount := (element->>'amount')::numeric;
        IF allocation_amount IS NULL OR allocation_amount <= 0 OR scale(allocation_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF invoice_uuid = ANY(seen_ids) THEN
            RAISE EXCEPTION 'duplicate_invoice_allocation' USING ERRCODE = '23514';
        END IF;
        seen_ids := array_append(seen_ids, invoice_uuid);
        SELECT company_id, organization_id, state,
               total - COALESCE((
                   SELECT SUM(amount) FROM receipt_allocations
                   WHERE invoice_id = sales_invoices.id AND release_date IS NULL
               ), 0)
        INTO invoice_company, invoice_customer, invoice_state, outstanding
        FROM sales_invoices
        WHERE id = invoice_uuid
        FOR UPDATE;
        IF invoice_company IS NULL OR invoice_company <> p_company THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        IF invoice_state IS DISTINCT FROM 'issued' THEN
            RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
        END IF;
        IF invoice_customer IS DISTINCT FROM entry.organization_id THEN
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

    INSERT INTO receipt_allocations (
        company_id, receipt_id, invoice_id, amount, allocation_date
    )
    SELECT p_company, entry.id, (item->>'invoice_id')::uuid, (item->>'amount')::numeric, p_date
    FROM jsonb_array_elements(p_allocations) AS item;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'allocate_receipt', p_key, fingerprint, entry.id
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'customer_receipt_allocated', 'success', p_actor, p_company, entry.journal_id,
        'customer receipt allocated'
    );
    RETURN entry.id;
END;
$$;

CREATE FUNCTION reverse_customer_receipt(
    p_company uuid,
    p_receipt uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_reason text
) RETURNS TABLE (receipt_id uuid, journal_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    entry customer_receipts%ROWTYPE;
    internal_key text;
    reversal uuid;
BEGIN
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_receipt::text || '|' || p_date::text || '|' || btrim(p_reason);
    existing_document := sales_take_idempotency(p_company, 'reverse_receipt', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        receipt_id := existing_document;
        SELECT reversal_journal_id INTO journal_id
        FROM customer_receipts
        WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry
    FROM customer_receipts
    WHERE id = p_receipt AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'receipt_reversed' USING ERRCODE = '23514';
    END IF;
    internal_key := 'rr' || replace(entry.id::text, '-', '');
    SELECT posted.journal_id INTO reversal
    FROM reverse_journal(p_company, entry.journal_id, p_actor, internal_key, p_date, btrim(p_reason)) AS posted;

    INSERT INTO sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (
        p_company, 'reverse_receipt', p_key, fingerprint, entry.id
    );
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'customer_receipt_reversed', 'success', p_actor, p_company, reversal, 'customer receipt reversed'
    );
    receipt_id := entry.id;
    journal_id := reversal;
    RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION sales_line_amounts(numeric, numeric, text, numeric, numeric) FROM PUBLIC;
REVOKE ALL ON FUNCTION sales_money_text(numeric) FROM PUBLIC;
REVOKE ALL ON FUNCTION sales_take_idempotency(uuid, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION issue_sales_quotation(uuid, uuid, uuid, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION convert_sales_quotation(uuid, uuid, uuid, text, date, date, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION issue_sales_invoice(uuid, uuid, uuid, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_customer_receipt(uuid, uuid, text, uuid, date, uuid, numeric, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION allocate_customer_receipt(uuid, uuid, uuid, text, date, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_customer_receipt(uuid, uuid, uuid, text, date, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION issue_sales_quotation(uuid, uuid, uuid, text, bigint) TO zoom_app;
GRANT EXECUTE ON FUNCTION convert_sales_quotation(uuid, uuid, uuid, text, date, date, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION issue_sales_invoice(uuid, uuid, uuid, text, bigint) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_customer_receipt(uuid, uuid, text, uuid, date, uuid, numeric, text, text, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION allocate_customer_receipt(uuid, uuid, uuid, text, date, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION reverse_customer_receipt(uuid, uuid, uuid, text, date, text) TO zoom_app;

REVOKE ALL ON TABLE
    tax_codes,
    sales_quotations,
    sales_quotation_lines,
    sales_invoices,
    sales_invoice_lines,
    customer_receipts,
    receipt_allocations,
    sales_idempotency_keys
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON
    tax_codes,
    sales_quotations,
    sales_quotation_lines,
    sales_invoices,
    sales_invoice_lines
TO zoom_app;
GRANT DELETE ON sales_quotation_lines, sales_invoice_lines TO zoom_app;
GRANT SELECT ON customer_receipts, receipt_allocations, sales_idempotency_keys TO zoom_app;
