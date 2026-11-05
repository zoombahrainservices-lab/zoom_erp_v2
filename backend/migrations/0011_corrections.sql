-- Customer credit notes and supplier credits keep the original invoice or bill
-- and its journal. A credit reduces revenue or cost, tax, and the receivable or
-- payable. An additional charge does the opposite and is issued by us to the
-- customer, or recorded from the supplier. A refund later settles an unapplied
-- credit or unused advance in cash and does not move revenue or cost again.
-- Receipt and payment reversal stays a separate workflow.

ALTER TABLE journals DROP CONSTRAINT journals_source_check;
ALTER TABLE journals
    ADD CONSTRAINT journals_source_check CHECK (
        source_kind IS NULL OR source_kind IN (
            'opening',
            'opening_reversed',
            'sales_invoice',
            'customer_receipt',
            'customer_credit',
            'customer_charge',
            'customer_refund',
            'supplier_bill',
            'supplier_payment',
            'supplier_credit',
            'supplier_charge',
            'supplier_refund',
            'direct_expense',
            'party_opening'
        )
    );

ALTER TABLE document_sequences DROP CONSTRAINT document_sequences_kind_check;
ALTER TABLE document_sequences
    ADD CONSTRAINT document_sequences_kind_check CHECK (
        document_kind IN (
            'quotation',
            'invoice',
            'customer_credit',
            'customer_charge',
            'customer_refund',
            'receipt',
            'bill',
            'supplier_credit',
            'supplier_charge',
            'supplier_refund',
            'payment',
            'expense',
            'receivable_opening',
            'payable_opening'
        )
    );

CREATE FUNCTION correction_slice(
    p_basis text,
    p_quantity numeric,
    p_net numeric,
    p_original_qty numeric,
    p_original_net numeric,
    p_original_tax numeric,
    p_used_qty numeric,
    p_used_net numeric,
    p_used_tax numeric
) RETURNS TABLE (quantity numeric, net_amount numeric, tax_amount numeric)
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    remaining_qty numeric := p_original_qty - p_used_qty;
    remaining_net numeric := p_original_net - p_used_net;
    remaining_tax numeric := p_original_tax - p_used_tax;
    next_qty numeric;
    next_net numeric;
    next_tax numeric;
BEGIN
    IF remaining_qty < 0 OR remaining_net < 0 OR remaining_tax < 0 THEN
        RAISE EXCEPTION 'credit_exceeds_remaining' USING ERRCODE = '23514';
    END IF;
    IF p_basis = 'quantity' THEN
        IF p_quantity IS NULL OR p_quantity <= 0 OR scale(p_quantity) > 4 THEN
            RAISE EXCEPTION 'quantity_invalid' USING ERRCODE = '23514';
        END IF;
        IF p_quantity > remaining_qty THEN
            RAISE EXCEPTION 'credit_exceeds_remaining' USING ERRCODE = '23514';
        END IF;
        next_qty := p_quantity;
        IF p_quantity = remaining_qty THEN
            next_net := remaining_net;
            next_tax := remaining_tax;
        ELSE
            next_net := round(p_original_net * p_quantity / p_original_qty, 3);
            next_tax := round(p_original_tax * p_quantity / p_original_qty, 3);
            IF next_net > remaining_net THEN
                next_net := remaining_net;
            END IF;
            IF next_tax > remaining_tax THEN
                next_tax := remaining_tax;
            END IF;
        END IF;
    ELSIF p_basis = 'amount' THEN
        IF p_net IS NULL OR p_net <= 0 OR scale(p_net) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF p_original_net <= 0 OR p_net > remaining_net THEN
            RAISE EXCEPTION 'credit_exceeds_remaining' USING ERRCODE = '23514';
        END IF;
        next_qty := 0;
        next_net := p_net;
        IF p_net = remaining_net THEN
            next_tax := remaining_tax;
        ELSE
            next_tax := round(p_original_tax * p_net / p_original_net, 3);
            IF next_tax > remaining_tax THEN
                next_tax := remaining_tax;
            END IF;
        END IF;
    ELSE
        RAISE EXCEPTION 'correction_basis' USING ERRCODE = '23514';
    END IF;
    IF next_net < 0 OR next_tax < 0 OR next_net + next_tax <= 0 THEN
        RAISE EXCEPTION 'credit_exceeds_remaining' USING ERRCODE = '23514';
    END IF;
    quantity := next_qty;
    net_amount := next_net;
    tax_amount := next_tax;
    RETURN NEXT;
END;
$$;

CREATE TABLE customer_corrections (
    id uuid PRIMARY KEY,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    source_invoice_id uuid NOT NULL REFERENCES sales_invoices (id),
    vertical_id uuid,
    kind text NOT NULL,
    correction_date date NOT NULL,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    document_number text NOT NULL,
    state text NOT NULL,
    net_total numeric NOT NULL,
    tax_total numeric NOT NULL,
    total numeric NOT NULL,
    journal_id uuid NOT NULL REFERENCES journals (id),
    reversal_journal_id uuid REFERENCES journals (id),
    reversal_date date,
    reversal_reason text,
    customer_name text NOT NULL,
    meaning text NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT customer_corrections_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT customer_corrections_kind_check CHECK (kind IN ('credit', 'additional_charge')),
    CONSTRAINT customer_corrections_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT customer_corrections_reference_check CHECK (char_length(reference) <= 80),
    CONSTRAINT customer_corrections_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT customer_corrections_reason_check CHECK (
        reversal_reason IS NULL OR char_length(reversal_reason) <= 200
    ),
    CONSTRAINT customer_corrections_money_check CHECK (
        scale(net_total) <= 3 AND scale(tax_total) <= 3 AND scale(total) <= 3
        AND net_total >= 0 AND tax_total >= 0 AND total > 0
        AND total = net_total + tax_total
    ),
    CONSTRAINT customer_corrections_reversal_shape_check CHECK (
        (state = 'posted' AND reversal_journal_id IS NULL AND reversal_date IS NULL)
        OR (state = 'reversed' AND reversal_journal_id IS NOT NULL AND reversal_date IS NOT NULL)
    )
);

CREATE UNIQUE INDEX customer_corrections_number_key
    ON customer_corrections (company_id, document_number);
CREATE INDEX customer_corrections_invoice_idx
    ON customer_corrections (source_invoice_id, correction_date);

CREATE TABLE customer_correction_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    correction_id uuid NOT NULL REFERENCES customer_corrections (id) ON DELETE CASCADE,
    source_line_id uuid NOT NULL REFERENCES sales_invoice_lines (id),
    line_number integer NOT NULL,
    basis text NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    net_amount numeric NOT NULL,
    tax_amount numeric NOT NULL,
    line_total numeric NOT NULL,
    tax_code text NOT NULL,
    tax_treatment text NOT NULL,
    tax_rate numeric NOT NULL,
    revenue_account_id uuid NOT NULL,
    output_account_id uuid,
    UNIQUE (correction_id, line_number),
    CONSTRAINT customer_correction_lines_basis_check CHECK (basis IN ('quantity', 'amount')),
    CONSTRAINT customer_correction_lines_quantity_check CHECK (
        quantity >= 0 AND scale(quantity) <= 4
    ),
    CONSTRAINT customer_correction_lines_money_check CHECK (
        scale(net_amount) <= 3 AND scale(tax_amount) <= 3 AND scale(line_total) <= 3
        AND net_amount >= 0 AND tax_amount >= 0 AND line_total = net_amount + tax_amount
        AND line_total > 0
    )
);

CREATE TABLE customer_credit_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    correction_id uuid NOT NULL REFERENCES customer_corrections (id) ON DELETE CASCADE,
    invoice_id uuid NOT NULL REFERENCES sales_invoices (id),
    vertical_id uuid,
    amount numeric NOT NULL,
    allocation_date date NOT NULL,
    release_date date,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT customer_credit_allocations_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999
    ),
    CONSTRAINT customer_credit_allocations_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id)
);

CREATE INDEX customer_credit_allocations_invoice_idx
    ON customer_credit_allocations (invoice_id);
CREATE INDEX customer_credit_allocations_correction_idx
    ON customer_credit_allocations (correction_id);

CREATE TABLE customer_refunds (
    id uuid PRIMARY KEY,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    vertical_id uuid,
    refund_date date NOT NULL,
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
    meaning text NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT customer_refunds_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT customer_refunds_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT customer_refunds_reference_check CHECK (char_length(reference) <= 80),
    CONSTRAINT customer_refunds_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT customer_refunds_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999
    ),
    CONSTRAINT customer_refunds_reversal_shape_check CHECK (
        (state = 'posted' AND reversal_journal_id IS NULL AND reversal_date IS NULL)
        OR (state = 'reversed' AND reversal_journal_id IS NOT NULL AND reversal_date IS NOT NULL)
    )
);

CREATE UNIQUE INDEX customer_refunds_number_key
    ON customer_refunds (company_id, document_number);

CREATE TABLE customer_refund_applications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    refund_id uuid NOT NULL REFERENCES customer_refunds (id) ON DELETE CASCADE,
    correction_id uuid REFERENCES customer_corrections (id),
    receipt_id uuid REFERENCES customer_receipts (id),
    amount numeric NOT NULL,
    release_date date,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT customer_refund_applications_target_check CHECK (
        (correction_id IS NOT NULL AND receipt_id IS NULL)
        OR (correction_id IS NULL AND receipt_id IS NOT NULL)
    ),
    CONSTRAINT customer_refund_applications_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999
    )
);

CREATE TABLE supplier_corrections (
    id uuid PRIMARY KEY,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    source_bill_id uuid NOT NULL REFERENCES supplier_bills (id),
    vertical_id uuid,
    kind text NOT NULL,
    correction_date date NOT NULL,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    document_number text NOT NULL,
    state text NOT NULL,
    net_total numeric NOT NULL,
    tax_total numeric NOT NULL,
    total numeric NOT NULL,
    journal_id uuid NOT NULL REFERENCES journals (id),
    reversal_journal_id uuid REFERENCES journals (id),
    reversal_date date,
    reversal_reason text,
    supplier_name text NOT NULL,
    meaning text NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT supplier_corrections_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT supplier_corrections_kind_check CHECK (kind IN ('credit', 'additional_charge')),
    CONSTRAINT supplier_corrections_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT supplier_corrections_reference_check CHECK (char_length(reference) <= 80),
    CONSTRAINT supplier_corrections_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT supplier_corrections_money_check CHECK (
        scale(net_total) <= 3 AND scale(tax_total) <= 3 AND scale(total) <= 3
        AND net_total >= 0 AND tax_total >= 0 AND total > 0
        AND total = net_total + tax_total
    ),
    CONSTRAINT supplier_corrections_reversal_shape_check CHECK (
        (state = 'posted' AND reversal_journal_id IS NULL AND reversal_date IS NULL)
        OR (state = 'reversed' AND reversal_journal_id IS NOT NULL AND reversal_date IS NOT NULL)
    )
);

CREATE UNIQUE INDEX supplier_corrections_number_key
    ON supplier_corrections (company_id, document_number);
CREATE INDEX supplier_corrections_bill_idx
    ON supplier_corrections (source_bill_id, correction_date);

CREATE TABLE supplier_correction_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    correction_id uuid NOT NULL REFERENCES supplier_corrections (id) ON DELETE CASCADE,
    source_line_id uuid NOT NULL REFERENCES supplier_bill_lines (id),
    line_number integer NOT NULL,
    basis text NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    net_amount numeric NOT NULL,
    tax_amount numeric NOT NULL,
    cost_amount numeric NOT NULL,
    line_total numeric NOT NULL,
    tax_code text NOT NULL,
    tax_treatment text NOT NULL,
    tax_rate numeric NOT NULL,
    recoverable boolean NOT NULL,
    account_id uuid NOT NULL,
    classification text NOT NULL,
    input_account_id uuid,
    UNIQUE (correction_id, line_number),
    CONSTRAINT supplier_correction_lines_basis_check CHECK (basis IN ('quantity', 'amount')),
    CONSTRAINT supplier_correction_lines_classification_check CHECK (
        classification IN ('expense', 'inventory', 'asset')
    ),
    CONSTRAINT supplier_correction_lines_quantity_check CHECK (
        quantity >= 0 AND scale(quantity) <= 4
    ),
    CONSTRAINT supplier_correction_lines_money_check CHECK (
        scale(net_amount) <= 3 AND scale(tax_amount) <= 3 AND scale(cost_amount) <= 3
        AND scale(line_total) <= 3
        AND net_amount >= 0 AND tax_amount >= 0 AND cost_amount >= 0
        AND line_total = net_amount + tax_amount AND line_total > 0
    )
);

CREATE TABLE supplier_credit_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    correction_id uuid NOT NULL REFERENCES supplier_corrections (id) ON DELETE CASCADE,
    bill_id uuid NOT NULL REFERENCES supplier_bills (id),
    vertical_id uuid,
    amount numeric NOT NULL,
    allocation_date date NOT NULL,
    release_date date,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT supplier_credit_allocations_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999
    ),
    CONSTRAINT supplier_credit_allocations_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id)
);

CREATE INDEX supplier_credit_allocations_bill_idx ON supplier_credit_allocations (bill_id);

CREATE TABLE supplier_refunds (
    id uuid PRIMARY KEY,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    vertical_id uuid,
    refund_date date NOT NULL,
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
    meaning text NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT supplier_refunds_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT supplier_refunds_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT supplier_refunds_reference_check CHECK (char_length(reference) <= 80),
    CONSTRAINT supplier_refunds_description_check CHECK (char_length(description) <= 200),
    CONSTRAINT supplier_refunds_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999
    ),
    CONSTRAINT supplier_refunds_reversal_shape_check CHECK (
        (state = 'posted' AND reversal_journal_id IS NULL AND reversal_date IS NULL)
        OR (state = 'reversed' AND reversal_journal_id IS NOT NULL AND reversal_date IS NOT NULL)
    )
);

CREATE UNIQUE INDEX supplier_refunds_number_key ON supplier_refunds (company_id, document_number);

CREATE TABLE supplier_refund_applications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    refund_id uuid NOT NULL REFERENCES supplier_refunds (id) ON DELETE CASCADE,
    correction_id uuid REFERENCES supplier_corrections (id),
    payment_id uuid REFERENCES supplier_payments (id),
    amount numeric NOT NULL,
    release_date date,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT supplier_refund_applications_target_check CHECK (
        (correction_id IS NOT NULL AND payment_id IS NULL)
        OR (correction_id IS NULL AND payment_id IS NOT NULL)
    ),
    CONSTRAINT supplier_refund_applications_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999
    )
);

CREATE TABLE correction_idempotency_keys (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    action text NOT NULL,
    idempotency_key text NOT NULL,
    request_fingerprint text NOT NULL,
    document_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, action, idempotency_key),
    CONSTRAINT correction_idempotency_action_check CHECK (
        action IN (
            'post_customer_correction',
            'allocate_customer_credit',
            'reverse_customer_correction',
            'post_customer_refund',
            'reverse_customer_refund',
            'apply_customer_receipt',
            'post_supplier_correction',
            'allocate_supplier_credit',
            'reverse_supplier_correction',
            'post_supplier_refund',
            'reverse_supplier_refund',
            'apply_supplier_payment'
        )
    )
);

CREATE FUNCTION correction_take_idempotency(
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
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':correction:' || p_action || ':' || p_key, 42));
    SELECT document_id, request_fingerprint
    INTO existing_document, existing_fingerprint
    FROM correction_idempotency_keys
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

CREATE FUNCTION invoice_amount_open(p_invoice uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT i.total
        - COALESCE((
            SELECT SUM(amount) FROM receipt_allocations
            WHERE invoice_id = i.id AND release_date IS NULL
        ), 0)
        - COALESCE((
            SELECT SUM(amount) FROM customer_credit_allocations
            WHERE invoice_id = i.id AND release_date IS NULL
        ), 0)
    FROM sales_invoices i
    WHERE i.id = p_invoice;
$$;

CREATE FUNCTION invoice_open_as_of(p_invoice uuid, p_as_of date) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT i.total
        - COALESCE((
            SELECT SUM(amount) FROM receipt_allocations
            WHERE invoice_id = i.id AND allocation_date <= p_as_of
              AND (release_date IS NULL OR release_date > p_as_of)
        ), 0)
        - COALESCE((
            SELECT SUM(amount) FROM customer_credit_allocations
            WHERE invoice_id = i.id AND allocation_date <= p_as_of
              AND (release_date IS NULL OR release_date > p_as_of)
        ), 0)
    FROM sales_invoices i
    WHERE i.id = p_invoice;
$$;

CREATE FUNCTION customer_credit_unapplied(p_correction uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT c.total
        - COALESCE((
            SELECT SUM(amount) FROM customer_credit_allocations
            WHERE correction_id = c.id AND release_date IS NULL
        ), 0)
        - COALESCE((
            SELECT SUM(a.amount)
            FROM customer_refund_applications a
            JOIN customer_refunds r ON r.id = a.refund_id
            WHERE a.correction_id = c.id AND r.state = 'posted' AND a.release_date IS NULL
        ), 0)
    FROM customer_corrections c
    WHERE c.id = p_correction AND c.kind = 'credit' AND c.state = 'posted';
$$;

CREATE FUNCTION customer_receipt_unapplied(p_receipt uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT r.amount
        - COALESCE((
            SELECT SUM(amount) FROM receipt_allocations
            WHERE receipt_id = r.id AND release_date IS NULL
        ), 0)
        - COALESCE((
            SELECT SUM(a.amount)
            FROM customer_refund_applications a
            JOIN customer_refunds refund ON refund.id = a.refund_id
            WHERE a.receipt_id = r.id AND refund.state = 'posted' AND a.release_date IS NULL
        ), 0)
    FROM customer_receipts r
    WHERE r.id = p_receipt AND r.state = 'posted';
$$;

ALTER TABLE receipt_allocations
    ADD COLUMN correction_id uuid REFERENCES customer_corrections (id);
ALTER TABLE supplier_payment_allocations
    ADD COLUMN correction_id uuid REFERENCES supplier_corrections (id);

CREATE FUNCTION customer_charge_open(p_correction uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT c.total - COALESCE((
        SELECT SUM(amount) FROM receipt_allocations
        WHERE correction_id = c.id AND release_date IS NULL
    ), 0)
    FROM customer_corrections c
    WHERE c.id = p_correction AND c.kind = 'additional_charge' AND c.state = 'posted';
$$;

CREATE FUNCTION bill_amount_open(p_bill uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT b.total
        - COALESCE((
            SELECT SUM(amount) FROM supplier_payment_allocations
            WHERE bill_id = b.id AND release_date IS NULL
        ), 0)
        - COALESCE((
            SELECT SUM(amount) FROM supplier_credit_allocations
            WHERE bill_id = b.id AND release_date IS NULL
        ), 0)
    FROM supplier_bills b
    WHERE b.id = p_bill;
$$;

CREATE FUNCTION bill_open_as_of(p_bill uuid, p_as_of date) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT b.total
        - COALESCE((
            SELECT SUM(amount) FROM supplier_payment_allocations
            WHERE bill_id = b.id AND allocation_date <= p_as_of
              AND (release_date IS NULL OR release_date > p_as_of)
        ), 0)
        - COALESCE((
            SELECT SUM(amount) FROM supplier_credit_allocations
            WHERE bill_id = b.id AND allocation_date <= p_as_of
              AND (release_date IS NULL OR release_date > p_as_of)
        ), 0)
    FROM supplier_bills b
    WHERE b.id = p_bill;
$$;

CREATE FUNCTION supplier_credit_unapplied(p_correction uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT c.total
        - COALESCE((
            SELECT SUM(amount) FROM supplier_credit_allocations
            WHERE correction_id = c.id AND release_date IS NULL
        ), 0)
        - COALESCE((
            SELECT SUM(a.amount)
            FROM supplier_refund_applications a
            JOIN supplier_refunds r ON r.id = a.refund_id
            WHERE a.correction_id = c.id AND r.state = 'posted' AND a.release_date IS NULL
        ), 0)
    FROM supplier_corrections c
    WHERE c.id = p_correction AND c.kind = 'credit' AND c.state = 'posted';
$$;

CREATE FUNCTION supplier_payment_unapplied(p_payment uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT p.amount
        - COALESCE((
            SELECT SUM(amount) FROM supplier_payment_allocations
            WHERE payment_id = p.id AND release_date IS NULL
        ), 0)
        - COALESCE((
            SELECT SUM(a.amount)
            FROM supplier_refund_applications a
            JOIN supplier_refunds r ON r.id = a.refund_id
            WHERE a.payment_id = p.id AND r.state = 'posted' AND a.release_date IS NULL
        ), 0)
    FROM supplier_payments p
    WHERE p.id = p_payment AND p.state = 'posted';
$$;

CREATE FUNCTION supplier_charge_open(p_correction uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT c.total - COALESCE((
        SELECT SUM(amount) FROM supplier_payment_allocations
        WHERE correction_id = c.id AND release_date IS NULL
    ), 0)
    FROM supplier_corrections c
    WHERE c.id = p_correction AND c.kind = 'additional_charge' AND c.state = 'posted';
$$;

CREATE FUNCTION customer_corrections_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'correction_locked' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_corrections_guard
BEFORE INSERT OR UPDATE OR DELETE ON customer_corrections
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER customer_correction_lines_guard
BEFORE INSERT OR UPDATE OR DELETE ON customer_correction_lines
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER customer_credit_allocations_guard
BEFORE INSERT OR UPDATE OR DELETE ON customer_credit_allocations
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER customer_refunds_guard
BEFORE INSERT OR UPDATE OR DELETE ON customer_refunds
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER customer_refund_applications_guard
BEFORE INSERT OR UPDATE OR DELETE ON customer_refund_applications
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER supplier_corrections_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_corrections
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER supplier_correction_lines_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_correction_lines
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER supplier_credit_allocations_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_credit_allocations
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER supplier_refunds_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_refunds
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE TRIGGER supplier_refund_applications_guard
BEFORE INSERT OR UPDATE OR DELETE ON supplier_refund_applications
FOR EACH ROW EXECUTE FUNCTION customer_corrections_guard();

CREATE FUNCTION customer_corrections_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.vertical_id := (SELECT vertical_id FROM sales_invoices WHERE id = NEW.source_invoice_id);
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_corrections_assign_vertical
BEFORE INSERT ON customer_corrections
FOR EACH ROW EXECUTE FUNCTION customer_corrections_assign_vertical();

CREATE TRIGGER customer_corrections_lock_vertical
BEFORE UPDATE ON customer_corrections
FOR EACH ROW EXECUTE FUNCTION lock_vertical_always();

CREATE FUNCTION customer_refunds_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_refunds_assign_vertical
BEFORE INSERT ON customer_refunds
FOR EACH ROW EXECUTE FUNCTION customer_refunds_assign_vertical();

CREATE TRIGGER customer_refunds_lock_vertical
BEFORE UPDATE ON customer_refunds
FOR EACH ROW EXECUTE FUNCTION lock_vertical_always();

CREATE FUNCTION supplier_corrections_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.vertical_id := (SELECT vertical_id FROM supplier_bills WHERE id = NEW.source_bill_id);
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_corrections_assign_vertical
BEFORE INSERT ON supplier_corrections
FOR EACH ROW EXECUTE FUNCTION supplier_corrections_assign_vertical();

CREATE TRIGGER supplier_corrections_lock_vertical
BEFORE UPDATE ON supplier_corrections
FOR EACH ROW EXECUTE FUNCTION lock_vertical_always();

CREATE FUNCTION supplier_refunds_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.vertical_id := posting_vertical();
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_refunds_assign_vertical
BEFORE INSERT ON supplier_refunds
FOR EACH ROW EXECUTE FUNCTION supplier_refunds_assign_vertical();

CREATE TRIGGER supplier_refunds_lock_vertical
BEFORE UPDATE ON supplier_refunds
FOR EACH ROW EXECUTE FUNCTION lock_vertical_always();

CREATE FUNCTION customer_credit_allocations_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    credit_vertical uuid;
    invoice_vertical uuid;
BEGIN
    SELECT vertical_id INTO credit_vertical FROM customer_corrections WHERE id = NEW.correction_id;
    SELECT vertical_id INTO invoice_vertical FROM sales_invoices WHERE id = NEW.invoice_id;
    IF credit_vertical IS DISTINCT FROM invoice_vertical THEN
        RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
    END IF;
    NEW.vertical_id := credit_vertical;
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_credit_allocations_assign_vertical
BEFORE INSERT ON customer_credit_allocations
FOR EACH ROW EXECUTE FUNCTION customer_credit_allocations_assign_vertical();

CREATE FUNCTION supplier_credit_allocations_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    credit_vertical uuid;
    bill_vertical uuid;
BEGIN
    SELECT vertical_id INTO credit_vertical FROM supplier_corrections WHERE id = NEW.correction_id;
    SELECT vertical_id INTO bill_vertical FROM supplier_bills WHERE id = NEW.bill_id;
    IF credit_vertical IS DISTINCT FROM bill_vertical THEN
        RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
    END IF;
    NEW.vertical_id := credit_vertical;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_credit_allocations_assign_vertical
BEFORE INSERT ON supplier_credit_allocations
FOR EACH ROW EXECUTE FUNCTION supplier_credit_allocations_assign_vertical();

ALTER TABLE receipt_allocations DROP CONSTRAINT receipt_allocations_target_check;
ALTER TABLE receipt_allocations
    ADD CONSTRAINT receipt_allocations_target_check CHECK (
        ((invoice_id IS NOT NULL)::int + (opening_id IS NOT NULL)::int + (correction_id IS NOT NULL)::int) = 1
    );

ALTER TABLE supplier_payment_allocations DROP CONSTRAINT supplier_payment_allocations_target_check;
ALTER TABLE supplier_payment_allocations
    ADD CONSTRAINT supplier_payment_allocations_target_check CHECK (
        ((bill_id IS NOT NULL)::int + (expense_id IS NOT NULL)::int
            + (opening_id IS NOT NULL)::int + (correction_id IS NOT NULL)::int) = 1
    );

CREATE OR REPLACE FUNCTION receipt_allocations_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    receipt_vertical uuid;
    target_vertical uuid;
BEGIN
    SELECT vertical_id INTO receipt_vertical FROM customer_receipts WHERE id = NEW.receipt_id;
    IF NEW.invoice_id IS NOT NULL THEN
        SELECT vertical_id INTO target_vertical FROM sales_invoices WHERE id = NEW.invoice_id;
    ELSIF NEW.opening_id IS NOT NULL THEN
        SELECT vertical_id INTO target_vertical FROM party_openings WHERE id = NEW.opening_id;
    ELSE
        SELECT vertical_id INTO target_vertical FROM customer_corrections WHERE id = NEW.correction_id;
    END IF;
    IF receipt_vertical IS DISTINCT FROM target_vertical THEN
        RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
    END IF;
    NEW.vertical_id := receipt_vertical;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION supplier_payment_allocations_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    payment_vertical uuid;
    target_vertical uuid;
BEGIN
    SELECT vertical_id INTO payment_vertical FROM supplier_payments WHERE id = NEW.payment_id;
    IF NEW.bill_id IS NOT NULL THEN
        SELECT vertical_id INTO target_vertical FROM supplier_bills WHERE id = NEW.bill_id;
    ELSIF NEW.expense_id IS NOT NULL THEN
        SELECT vertical_id INTO target_vertical FROM direct_expenses WHERE id = NEW.expense_id;
    ELSIF NEW.opening_id IS NOT NULL THEN
        SELECT vertical_id INTO target_vertical FROM party_openings WHERE id = NEW.opening_id;
    ELSE
        SELECT vertical_id INTO target_vertical FROM supplier_corrections WHERE id = NEW.correction_id;
    END IF;
    IF payment_vertical IS DISTINCT FROM target_vertical THEN
        RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
    END IF;
    NEW.vertical_id := payment_vertical;
    RETURN NEW;
END;
$$;

CREATE FUNCTION receipt_allocations_respect_corrections() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    open_amount numeric;
    available numeric;
BEGIN
    IF NEW.invoice_id IS NOT NULL THEN
        open_amount := invoice_amount_open(NEW.invoice_id);
        IF open_amount IS NULL OR NEW.amount > open_amount THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
    END IF;
    IF NEW.correction_id IS NOT NULL THEN
        open_amount := customer_charge_open(NEW.correction_id);
        IF open_amount IS NULL OR NEW.amount > open_amount THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
    END IF;
    available := customer_receipt_unapplied(NEW.receipt_id);
    IF available IS NULL OR NEW.amount > available THEN
        RAISE EXCEPTION 'allocation_exceeds_receipt' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER receipt_allocations_respect_corrections
BEFORE INSERT ON receipt_allocations
FOR EACH ROW EXECUTE FUNCTION receipt_allocations_respect_corrections();

CREATE FUNCTION supplier_payment_allocations_respect_corrections() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    open_amount numeric;
    available numeric;
BEGIN
    IF NEW.bill_id IS NOT NULL THEN
        open_amount := bill_amount_open(NEW.bill_id);
        IF open_amount IS NULL OR NEW.amount > open_amount THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
    END IF;
    IF NEW.correction_id IS NOT NULL THEN
        open_amount := supplier_charge_open(NEW.correction_id);
        IF open_amount IS NULL OR NEW.amount > open_amount THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
    END IF;
    available := supplier_payment_unapplied(NEW.payment_id);
    IF available IS NULL OR NEW.amount > available THEN
        RAISE EXCEPTION 'allocation_exceeds_receipt' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_payment_allocations_respect_corrections
BEFORE INSERT ON supplier_payment_allocations
FOR EACH ROW EXECUTE FUNCTION supplier_payment_allocations_respect_corrections();

CREATE OR REPLACE FUNCTION journals_assign_vertical() RETURNS trigger
LANGUAGE plpgsql AS $$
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
    ELSIF NEW.source_kind IN (
        'opening', 'customer_receipt', 'supplier_payment', 'party_opening',
        'customer_credit', 'customer_charge', 'customer_refund',
        'supplier_credit', 'supplier_charge', 'supplier_refund'
    ) THEN
        NEW.vertical_id := posting_vertical();
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION protect_sales_journal_reversal() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    original_kind text;
    correction_uuid uuid;
BEGIN
    IF NEW.reversal_of_journal_id IS NULL OR NEW.state IS DISTINCT FROM 'posted' THEN
        RETURN NEW;
    END IF;
    SELECT source_kind INTO original_kind FROM journals WHERE id = NEW.reversal_of_journal_id;
    IF original_kind = 'sales_invoice' THEN
        RAISE EXCEPTION 'credit_note_required' USING ERRCODE = '23514';
    END IF;
    IF original_kind = 'supplier_bill' THEN
        RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
    END IF;
    IF original_kind = 'direct_expense' THEN
        RAISE EXCEPTION 'expense_correction_unconfigured' USING ERRCODE = '23514';
    END IF;
    IF original_kind IN ('customer_credit', 'customer_charge') THEN
        SELECT id INTO correction_uuid FROM customer_corrections
        WHERE journal_id = NEW.reversal_of_journal_id;
        IF EXISTS (
            SELECT 1 FROM customer_refund_applications a
            JOIN customer_refunds r ON r.id = a.refund_id
            WHERE a.correction_id = correction_uuid AND r.state = 'posted' AND a.release_date IS NULL
        ) THEN
            RAISE EXCEPTION 'refund_applied' USING ERRCODE = '23514';
        END IF;
        UPDATE customer_corrections
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE customer_credit_allocations
        SET release_date = NEW.accounting_date
        WHERE correction_id = correction_uuid AND release_date IS NULL;
        UPDATE receipt_allocations
        SET release_date = NEW.accounting_date
        WHERE correction_id = correction_uuid AND release_date IS NULL;
    END IF;
    IF original_kind IN ('supplier_credit', 'supplier_charge') THEN
        SELECT id INTO correction_uuid FROM supplier_corrections
        WHERE journal_id = NEW.reversal_of_journal_id;
        IF EXISTS (
            SELECT 1 FROM supplier_refund_applications a
            JOIN supplier_refunds r ON r.id = a.refund_id
            WHERE a.correction_id = correction_uuid AND r.state = 'posted' AND a.release_date IS NULL
        ) THEN
            RAISE EXCEPTION 'refund_applied' USING ERRCODE = '23514';
        END IF;
        UPDATE supplier_corrections
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE supplier_credit_allocations
        SET release_date = NEW.accounting_date
        WHERE correction_id = correction_uuid AND release_date IS NULL;
        UPDATE supplier_payment_allocations
        SET release_date = NEW.accounting_date
        WHERE correction_id = correction_uuid AND release_date IS NULL;
    END IF;
    IF original_kind = 'customer_refund' THEN
        UPDATE customer_refunds
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE customer_refund_applications
        SET release_date = NEW.accounting_date
        WHERE refund_id IN (
            SELECT id FROM customer_refunds WHERE journal_id = NEW.reversal_of_journal_id
        ) AND release_date IS NULL;
    END IF;
    IF original_kind = 'supplier_refund' THEN
        UPDATE supplier_refunds
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE supplier_refund_applications
        SET release_date = NEW.accounting_date
        WHERE refund_id IN (
            SELECT id FROM supplier_refunds WHERE journal_id = NEW.reversal_of_journal_id
        ) AND release_date IS NULL;
    END IF;
    IF original_kind = 'customer_receipt' THEN
        IF EXISTS (
            SELECT 1 FROM customer_refund_applications a
            JOIN customer_refunds r ON r.id = a.refund_id
            JOIN customer_receipts receipt ON receipt.id = a.receipt_id
            WHERE receipt.journal_id = NEW.reversal_of_journal_id
              AND r.state = 'posted' AND a.release_date IS NULL
        ) THEN
            RAISE EXCEPTION 'refund_applied' USING ERRCODE = '23514';
        END IF;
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
        IF EXISTS (
            SELECT 1 FROM supplier_refund_applications a
            JOIN supplier_refunds r ON r.id = a.refund_id
            JOIN supplier_payments payment ON payment.id = a.payment_id
            WHERE payment.journal_id = NEW.reversal_of_journal_id
              AND r.state = 'posted' AND a.release_date IS NULL
        ) THEN
            RAISE EXCEPTION 'refund_applied' USING ERRCODE = '23514';
        END IF;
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
