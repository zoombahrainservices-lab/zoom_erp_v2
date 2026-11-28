-- Proformas, sales orders, and delivery notes are commercial documents.
-- They receive their own numbers and do not create a receivable or a journal.
-- Other income posts one cash-and-income journal. It is not a customer receipt.
-- An asset-sale draft only links an asset. Disposal accounting is not posted here.

INSERT INTO reference_document_types
    (legacy_kind, code, name, allocation_event, financial, implemented, direction)
VALUES
    ('proforma', 'PFI', 'Proforma invoice', 'Issue. A proforma does not post a journal or create a receivable.', false, true, NULL),
    ('sales_order', 'SOR', 'Sales order', 'Confirmation. A sales order does not post a journal.', false, true, NULL),
    ('delivery_note', 'DLN', 'Delivery note', 'Issue. A delivery note records quantities delivered. It does not post a journal or change stock.', false, true, NULL),
    ('other_income', 'OIN', 'Other income', 'Official post of a cash or bank receipt to an other-income account. It is not a customer receipt.', true, true, NULL);

CREATE FUNCTION allocate_commercial_number(
    p_company uuid,
    p_kind text,
    p_vertical uuid,
    p_date date,
    p_group boolean,
    p_source uuid
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF p_kind NOT IN ('proforma', 'sales_order', 'delivery_note', 'other_income') THEN
        RAISE EXCEPTION 'document_kind' USING ERRCODE = '23514';
    END IF;
    PERFORM reference_context(p_vertical, p_date, COALESCE(p_group, false), p_source);
    RETURN allocate_document_number(p_company, p_kind);
END;
$$;

REVOKE ALL ON FUNCTION allocate_commercial_number(uuid, text, uuid, date, boolean, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION allocate_commercial_number(uuid, text, uuid, date, boolean, uuid) TO zoom_app;

CREATE TABLE sales_proformas (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    contact_id uuid REFERENCES organization_contacts (id) ON DELETE SET NULL,
    vertical_id uuid,
    group_numbering boolean NOT NULL DEFAULT false,
    state text NOT NULL DEFAULT 'draft',
    version bigint NOT NULL DEFAULT 1,
    proforma_date date NOT NULL,
    valid_until date,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    document_number text,
    subtotal numeric NOT NULL,
    discount_total numeric NOT NULL,
    tax_total numeric NOT NULL,
    total numeric NOT NULL,
    customer_name text NOT NULL DEFAULT '',
    converted_invoice_id uuid,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT sales_proformas_state_check CHECK (
        state IN ('draft', 'issued', 'converted', 'cancelled')
    ),
    CONSTRAINT sales_proformas_version_check CHECK (version > 0),
    CONSTRAINT sales_proformas_text_check CHECK (
        char_length(reference) <= 40 AND char_length(description) <= 200
    ),
    CONSTRAINT sales_proformas_valid_check CHECK (
        valid_until IS NULL OR valid_until >= proforma_date
    ),
    CONSTRAINT sales_proformas_money_check CHECK (
        scale(subtotal) <= 3 AND scale(discount_total) <= 3
        AND scale(tax_total) <= 3 AND scale(total) <= 3
        AND subtotal >= 0 AND discount_total >= 0 AND tax_total >= 0 AND total >= 0
    ),
    CONSTRAINT sales_proformas_numbering_check CHECK (
        NOT (group_numbering AND vertical_id IS NOT NULL)
    )
);

CREATE UNIQUE INDEX sales_proformas_number_key
    ON sales_proformas (company_id, document_number)
    WHERE document_number IS NOT NULL;

CREATE TABLE sales_proforma_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    proforma_id uuid NOT NULL REFERENCES sales_proformas (id) ON DELETE CASCADE,
    line_number integer NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    unit text NOT NULL DEFAULT '',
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
    UNIQUE (proforma_id, line_number),
    CONSTRAINT sales_proforma_lines_text_check CHECK (
        char_length(btrim(description)) BETWEEN 1 AND 200
        AND char_length(unit) <= 24
        AND discount_kind IN ('percent', 'amount')
    ),
    CONSTRAINT sales_proforma_lines_quantity_check CHECK (
        quantity > 0 AND scale(quantity) <= 4
    ),
    CONSTRAINT sales_proforma_lines_money_check CHECK (
        unit_price >= 0 AND scale(unit_price) <= 3
        AND scale(extended_amount) <= 3 AND scale(discount_amount) <= 3
        AND scale(net_amount) <= 3 AND scale(tax_amount) <= 3 AND scale(line_total) <= 3
        AND extended_amount >= 0 AND discount_amount >= 0 AND net_amount >= 0
        AND tax_amount >= 0 AND line_total >= 0
    )
);

CREATE TABLE sales_orders (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    contact_id uuid REFERENCES organization_contacts (id) ON DELETE SET NULL,
    quotation_id uuid REFERENCES sales_quotations (id),
    vertical_id uuid,
    group_numbering boolean NOT NULL DEFAULT false,
    state text NOT NULL DEFAULT 'draft',
    version bigint NOT NULL DEFAULT 1,
    order_date date NOT NULL,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    document_number text,
    subtotal numeric NOT NULL,
    discount_total numeric NOT NULL,
    tax_total numeric NOT NULL,
    total numeric NOT NULL,
    customer_name text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT sales_orders_state_check CHECK (
        state IN ('draft', 'confirmed', 'closed', 'cancelled')
    ),
    CONSTRAINT sales_orders_version_check CHECK (version > 0),
    CONSTRAINT sales_orders_text_check CHECK (
        char_length(reference) <= 40 AND char_length(description) <= 200
    ),
    CONSTRAINT sales_orders_money_check CHECK (
        scale(subtotal) <= 3 AND scale(discount_total) <= 3
        AND scale(tax_total) <= 3 AND scale(total) <= 3
        AND subtotal >= 0 AND discount_total >= 0 AND tax_total >= 0 AND total >= 0
    ),
    CONSTRAINT sales_orders_numbering_check CHECK (
        NOT (group_numbering AND vertical_id IS NOT NULL)
    )
);

CREATE UNIQUE INDEX sales_orders_quotation_key
    ON sales_orders (quotation_id)
    WHERE quotation_id IS NOT NULL AND state <> 'cancelled';

CREATE UNIQUE INDEX sales_orders_number_key
    ON sales_orders (company_id, document_number)
    WHERE document_number IS NOT NULL;

CREATE TABLE sales_order_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL REFERENCES sales_orders (id) ON DELETE CASCADE,
    line_number integer NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    unit text NOT NULL DEFAULT '',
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
    UNIQUE (order_id, line_number),
    CONSTRAINT sales_order_lines_text_check CHECK (
        char_length(btrim(description)) BETWEEN 1 AND 200
        AND char_length(unit) <= 24
        AND discount_kind IN ('percent', 'amount')
    ),
    CONSTRAINT sales_order_lines_quantity_check CHECK (
        quantity > 0 AND scale(quantity) <= 4
    ),
    CONSTRAINT sales_order_lines_money_check CHECK (
        unit_price >= 0 AND scale(unit_price) <= 3
        AND scale(extended_amount) <= 3 AND scale(discount_amount) <= 3
        AND scale(net_amount) <= 3 AND scale(tax_amount) <= 3 AND scale(line_total) <= 3
    )
);

ALTER TABLE sales_invoices
    ADD COLUMN sales_order_id uuid REFERENCES sales_orders (id),
    ADD COLUMN source_proforma_id uuid REFERENCES sales_proformas (id);

ALTER TABLE sales_proformas
    ADD CONSTRAINT sales_proformas_invoice_fkey
    FOREIGN KEY (converted_invoice_id) REFERENCES sales_invoices (id);

ALTER TABLE sales_invoice_lines
    ADD COLUMN order_line_id uuid REFERENCES sales_order_lines (id);

CREATE TABLE sales_delivery_notes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id),
    sales_order_id uuid REFERENCES sales_orders (id),
    invoice_id uuid REFERENCES sales_invoices (id),
    vertical_id uuid,
    group_numbering boolean NOT NULL DEFAULT false,
    state text NOT NULL DEFAULT 'draft',
    version bigint NOT NULL DEFAULT 1,
    delivery_date date NOT NULL,
    reference text NOT NULL DEFAULT '',
    description text NOT NULL DEFAULT '',
    document_number text,
    customer_name text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT sales_delivery_notes_state_check CHECK (
        state IN ('draft', 'issued', 'cancelled')
    ),
    CONSTRAINT sales_delivery_notes_version_check CHECK (version > 0),
    CONSTRAINT sales_delivery_notes_text_check CHECK (
        char_length(reference) <= 40 AND char_length(description) <= 200
    ),
    CONSTRAINT sales_delivery_notes_numbering_check CHECK (
        NOT (group_numbering AND vertical_id IS NOT NULL)
    )
);

CREATE UNIQUE INDEX sales_delivery_notes_number_key
    ON sales_delivery_notes (company_id, document_number)
    WHERE document_number IS NOT NULL;

CREATE TABLE sales_delivery_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    delivery_note_id uuid NOT NULL REFERENCES sales_delivery_notes (id) ON DELETE CASCADE,
    order_line_id uuid REFERENCES sales_order_lines (id),
    line_number integer NOT NULL,
    description text NOT NULL,
    quantity numeric NOT NULL,
    UNIQUE (delivery_note_id, line_number),
    CONSTRAINT sales_delivery_lines_text_check CHECK (
        char_length(btrim(description)) BETWEEN 1 AND 200
    ),
    CONSTRAINT sales_delivery_lines_quantity_check CHECK (
        quantity > 0 AND scale(quantity) <= 4
    )
);

CREATE TABLE asset_sale_drafts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    asset_id uuid NOT NULL,
    organization_id uuid REFERENCES organizations (id),
    sale_date date NOT NULL,
    proposed_amount numeric NOT NULL,
    notes text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id),
    CONSTRAINT asset_sale_drafts_amount_check CHECK (
        proposed_amount >= 0 AND scale(proposed_amount) <= 3
    ),
    CONSTRAINT asset_sale_drafts_notes_check CHECK (char_length(notes) <= 200)
);

CREATE TABLE other_income_receipts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    income_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    cash_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    organization_id uuid REFERENCES organizations (id),
    vertical_id uuid,
    group_numbering boolean NOT NULL DEFAULT false,
    receipt_date date NOT NULL,
    amount numeric NOT NULL,
    description text NOT NULL,
    document_number text,
    journal_id uuid REFERENCES journals (id),
    idempotency_key text NOT NULL,
    state text NOT NULL DEFAULT 'posted',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, idempotency_key),
    CONSTRAINT other_income_receipts_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3
    ),
    CONSTRAINT other_income_receipts_text_check CHECK (
        char_length(btrim(description)) BETWEEN 1 AND 200
        AND char_length(idempotency_key) BETWEEN 8 AND 80
    ),
    CONSTRAINT other_income_receipts_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT other_income_receipts_numbering_check CHECK (
        NOT (group_numbering AND vertical_id IS NOT NULL)
    )
);

CREATE UNIQUE INDEX other_income_receipts_number_key
    ON other_income_receipts (company_id, document_number)
    WHERE document_number IS NOT NULL;

CREATE TABLE customer_physical_returns (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    invoice_id uuid NOT NULL REFERENCES sales_invoices (id),
    correction_id uuid NOT NULL REFERENCES customer_corrections (id),
    line_number integer NOT NULL,
    quantity numeric NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (correction_id, line_number),
    CONSTRAINT customer_physical_returns_quantity_check CHECK (
        quantity > 0 AND scale(quantity) <= 4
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
            'customer_credit',
            'customer_charge',
            'customer_refund',
            'supplier_bill',
            'supplier_payment',
            'supplier_credit',
            'supplier_charge',
            'supplier_refund',
            'direct_expense',
            'party_opening',
            'bank_transfer',
            'bank_charge',
            'bank_interest',
            'other_income'
        )
    );

ALTER TABLE security_audit_events DROP CONSTRAINT security_audit_events_document_check;
ALTER TABLE security_audit_events ADD CONSTRAINT security_audit_events_document_check CHECK (
    (document_kind IS NULL) = (document_id IS NULL)
    AND (
        document_kind IS NULL OR document_kind IN (
            'sales_quotation', 'sales_invoice', 'customer_receipt', 'customer_credit',
            'customer_charge', 'customer_refund', 'supplier_bill', 'supplier_payment',
            'supplier_credit', 'supplier_charge', 'supplier_refund', 'direct_expense',
            'party_opening', 'bank_transfer', 'job',
            'asset', 'asset_document', 'asset_assignment', 'asset_maintenance',
            'asset_allocation', 'staff_member', 'company_obligation',
            'business_activity', 'reporting_group', 'activity_allocation',
            'customer_attribution', 'result_allocation',
            'organization', 'accounting_account', 'import_session', 'journal',
            'sales_proforma', 'sales_order', 'delivery_note', 'asset_sale', 'other_income',
            'physical_return'
        )
    )
);

CREATE OR REPLACE FUNCTION organization_usage(p_company uuid, p_org uuid) RETURNS integer
LANGUAGE sql
STABLE
AS $$
    SELECT (
        (SELECT COUNT(*) FROM sales_quotations WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM sales_invoices WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM customer_receipts WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM supplier_bills WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM direct_expenses WHERE company_id = p_company AND (organization_id = p_org OR customer_organization_id = p_org))
        + (SELECT COUNT(*) FROM supplier_payments WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM customer_corrections WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM supplier_corrections WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM customer_refunds WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM supplier_refunds WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM party_openings WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM enquiries WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM jobs WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM staff_members WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM assets WHERE company_id = p_company AND supplier_organization_id = p_org)
        + (SELECT COUNT(*) FROM sales_proformas WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM sales_orders WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM sales_delivery_notes WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM asset_sale_drafts WHERE company_id = p_company AND organization_id = p_org)
        + (SELECT COUNT(*) FROM other_income_receipts WHERE company_id = p_company AND organization_id = p_org)
    )::integer;
$$;

GRANT SELECT, INSERT, UPDATE, DELETE ON
    sales_proformas, sales_proforma_lines,
    sales_orders, sales_order_lines,
    sales_delivery_notes, sales_delivery_lines,
    asset_sale_drafts, other_income_receipts, customer_physical_returns
    TO zoom_app;
GRANT EXECUTE ON FUNCTION organization_usage(uuid, uuid) TO zoom_app;
