-- Line units stay with the draft so a later edit and the printed invoice
-- show the same unit. Website and social media are optional party details.

ALTER TABLE sales_invoice_lines
    ADD COLUMN unit text NOT NULL DEFAULT '';

ALTER TABLE sales_invoice_lines
    ADD CONSTRAINT sales_invoice_lines_unit_check CHECK (char_length(unit) <= 24);

ALTER TABLE sales_quotation_lines
    ADD COLUMN unit text NOT NULL DEFAULT '';

ALTER TABLE sales_quotation_lines
    ADD CONSTRAINT sales_quotation_lines_unit_check CHECK (char_length(unit) <= 24);

ALTER TABLE organizations
    ADD COLUMN website text NOT NULL DEFAULT '',
    ADD COLUMN social_media text NOT NULL DEFAULT '';

ALTER TABLE organizations
    ADD CONSTRAINT organizations_website_check CHECK (char_length(website) <= 200),
    ADD CONSTRAINT organizations_social_check CHECK (char_length(social_media) <= 200);

CREATE OR REPLACE FUNCTION convert_sales_quotation(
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
        invoice_id, line_number, description, quantity, unit, unit_price, discount_kind,
        discount_value, tax_code_id, revenue_account_id, extended_amount, discount_amount,
        net_amount, tax_amount, line_total
    )
    SELECT
        new_id, line_number, description, quantity, unit, unit_price, discount_kind,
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
