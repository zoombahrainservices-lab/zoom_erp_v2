-- Posting functions for credit notes, additional charges, allocations, and refunds.
-- Original invoices, bills, and their journals are not updated except by later
-- allocation rows. A refund settles a credit balance and does not post revenue
-- or cost.

CREATE FUNCTION post_customer_correction(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_invoice uuid,
    p_kind text,
    p_date date,
    p_reference text,
    p_description text,
    p_lines jsonb
) RETURNS TABLE (correction_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    reference_text text;
    description_text text;
    entry sales_invoices%ROWTYPE;
    source sales_invoice_lines%ROWTYPE;
    element jsonb;
    computed jsonb := '[]'::jsonb;
    seen integer[] := ARRAY[]::integer[];
    line_no integer;
    basis_text text;
    qty numeric;
    requested_net numeric;
    slice record;
    db_qty numeric;
    db_net numeric;
    db_tax numeric;
    extra_qty numeric;
    extra_net numeric;
    extra_tax numeric;
    account_company uuid;
    account_type text;
    account_active boolean;
    receivable uuid;
    period_id uuid;
    header_net numeric;
    header_tax numeric;
    header_total numeric;
    assigned text;
    number_kind text;
    journal_kind text;
    meaning_text text;
    new_id uuid;
    new_journal uuid;
    journal_version bigint;
    open_amount numeric;
    apply_amount numeric;
BEGIN
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'correction_text' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_kind NOT IN ('credit', 'additional_charge') THEN
        RAISE EXCEPTION 'correction_kind' USING ERRCODE = '23514';
    END IF;
    IF jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'line_number', (item->>'line_number'),
        'basis', item->>'basis',
        'quantity', COALESCE(item->>'quantity', ''),
        'net_amount', COALESCE(item->>'net_amount', '')
    ) ORDER BY (item->>'line_number')), '[]'::jsonb)
    INTO normalized
    FROM jsonb_array_elements(p_lines) AS item;
    fingerprint := p_invoice::text || '|' || p_kind || '|' || p_date::text || '|'
        || reference_text || '|' || description_text || '|' || normalized::text;
    existing_document := correction_take_idempotency(
        p_company, 'post_customer_correction', p_key, fingerprint
    );
    IF existing_document IS NOT NULL THEN
        correction_id := existing_document;
        SELECT c.journal_id, c.document_number INTO journal_id, document_number
        FROM customer_corrections c WHERE c.id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO entry FROM sales_invoices
    WHERE id = p_invoice AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'issued' THEN
        RAISE EXCEPTION 'source_not_posted' USING ERRCODE = '23514';
    END IF;
    IF p_date < entry.invoice_date THEN
        RAISE EXCEPTION 'correction_before_source' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('invoice-correction:' || entry.id::text, 42));
    PERFORM 1 FROM customer_corrections WHERE source_invoice_id = entry.id FOR UPDATE;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM organizations
        WHERE id = entry.organization_id AND company_id = p_company AND is_customer AND active
    ) THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO receivable
    FROM journal_lines
    WHERE journal_id = entry.journal_id AND debit = entry.total
    LIMIT 1;
    IF receivable IS NULL THEN
        RAISE EXCEPTION 'receivable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, account_type, active INTO account_company, account_type, account_active
    FROM accounting_accounts WHERE id = receivable FOR UPDATE;
    IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'asset' OR NOT account_active THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;

    FOR element IN SELECT item FROM jsonb_array_elements(p_lines) AS item ORDER BY (item->>'line_number')
    LOOP
        IF COALESCE(element->>'line_number', '') !~ '^[0-9]+$' THEN
            RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
        END IF;
        line_no := (element->>'line_number')::integer;
        IF line_no = ANY(seen) THEN
            RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
        END IF;
        seen := array_append(seen, line_no);
        basis_text := element->>'basis';
        SELECT * INTO source FROM sales_invoice_lines
        WHERE invoice_id = entry.id AND line_number = line_no
        FOR UPDATE;
        IF NOT FOUND OR source.tax_rate IS NULL OR source.tax_treatment IS NULL OR source.revenue_account_id IS NULL THEN
            RAISE EXCEPTION 'source_not_posted' USING ERRCODE = '23514';
        END IF;
        BEGIN
            qty := NULLIF(element->>'quantity', '')::numeric;
            requested_net := NULLIF(element->>'net_amount', '')::numeric;
        EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END;
        SELECT COALESCE(SUM(l.quantity) FILTER (WHERE l.basis = 'quantity'), 0),
               COALESCE(SUM(l.net_amount), 0),
               COALESCE(SUM(l.tax_amount), 0)
        INTO db_qty, db_net, db_tax
        FROM customer_correction_lines l
        JOIN customer_corrections c ON c.id = l.correction_id
        WHERE l.source_line_id = source.id AND c.kind = p_kind
          AND c.state = 'posted' AND c.reversal_date IS NULL;
        SELECT COALESCE(SUM((item->>'quantity')::numeric) FILTER (WHERE item->>'basis' = 'quantity'), 0),
               COALESCE(SUM((item->>'net_amount')::numeric), 0),
               COALESCE(SUM((item->>'tax_amount')::numeric), 0)
        INTO extra_qty, extra_net, extra_tax
        FROM jsonb_array_elements(computed) AS item
        WHERE item->>'source_line_id' = source.id::text;
        SELECT * INTO slice FROM correction_slice(
            basis_text, qty, requested_net, source.quantity, source.net_amount, source.tax_amount,
            db_qty + extra_qty, db_net + extra_net, db_tax + extra_tax
        );
        IF slice.tax_amount > 0 AND source.output_account_id IS NULL THEN
            RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
        END IF;
        SELECT company_id, account_type, active INTO account_company, account_type, account_active
        FROM accounting_accounts WHERE id = source.revenue_account_id FOR UPDATE;
        IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'income' OR NOT account_active THEN
            RAISE EXCEPTION 'revenue_account' USING ERRCODE = '23514';
        END IF;
        IF source.output_account_id IS NOT NULL THEN
            SELECT company_id, account_type, active INTO account_company, account_type, account_active
            FROM accounting_accounts WHERE id = source.output_account_id FOR UPDATE;
            IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'liability' OR NOT account_active THEN
                RAISE EXCEPTION 'tax_account_required' USING ERRCODE = '23514';
            END IF;
        END IF;
        computed := computed || jsonb_build_array(jsonb_build_object(
            'source_line_id', source.id,
            'line_number', line_no,
            'basis', basis_text,
            'description', source.description,
            'quantity', slice.quantity,
            'net_amount', slice.net_amount,
            'tax_amount', slice.tax_amount,
            'tax_code', COALESCE(source.tax_code, ''),
            'tax_treatment', source.tax_treatment,
            'tax_rate', source.tax_rate,
            'revenue_account_id', source.revenue_account_id,
            'output_account_id', source.output_account_id
        ));
    END LOOP;

    SELECT COALESCE(SUM((item->>'net_amount')::numeric), 0),
           COALESCE(SUM((item->>'tax_amount')::numeric), 0)
    INTO header_net, header_tax
    FROM jsonb_array_elements(computed) AS item;
    header_total := header_net + header_tax;
    IF header_total <= 0 THEN
        RAISE EXCEPTION 'credit_exceeds_remaining' USING ERRCODE = '23514';
    END IF;
    IF p_kind = 'credit' THEN
        number_kind := 'customer_credit';
        journal_kind := 'customer_credit';
        meaning_text := 'Customer credit note issued by us. It reduces sales revenue, output VAT, and the customer receivable. It does not move cash.';
    ELSE
        number_kind := 'customer_charge';
        journal_kind := 'customer_charge';
        meaning_text := 'Customer additional charge issued by us. It increases sales revenue, output VAT, and the customer receivable. It is not a supplier document.';
    END IF;
    assigned := allocate_document_number(p_company, number_kind);
    new_id := gen_random_uuid();
    PERFORM set_config('zoom.posting_vertical', COALESCE(entry.vertical_id::text, ''), true);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left(meaning_text || ' ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, journal_kind, new_id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO customer_corrections (
        id, company_id, organization_id, source_invoice_id, kind, correction_date, reference,
        description, document_number, state, net_total, tax_total, total, journal_id,
        customer_name, meaning, created_by
    ) VALUES (
        new_id, p_company, entry.organization_id, entry.id, p_kind, p_date, reference_text,
        description_text, assigned, 'posted', header_net, header_tax, header_total, new_journal,
        entry.customer_name, meaning_text, p_actor
    );
    INSERT INTO customer_correction_lines (
        correction_id, source_line_id, line_number, basis, description, quantity, net_amount,
        tax_amount, line_total, tax_code, tax_treatment, tax_rate, revenue_account_id, output_account_id
    )
    SELECT new_id, (item->>'source_line_id')::uuid, (item->>'line_number')::integer, item->>'basis',
           item->>'description', (item->>'quantity')::numeric, (item->>'net_amount')::numeric,
           (item->>'tax_amount')::numeric,
           (item->>'net_amount')::numeric + (item->>'tax_amount')::numeric,
           item->>'tax_code', item->>'tax_treatment', (item->>'tax_rate')::numeric,
           (item->>'revenue_account_id')::uuid, NULLIF(item->>'output_account_id', '')::uuid
    FROM jsonb_array_elements(computed) AS item;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id,
           line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, revenue_account_id AS account_id,
               CASE WHEN p_kind = 'credit' THEN 'Sales credit' ELSE 'Additional sales charge' END AS line_description,
               CASE WHEN p_kind = 'credit' THEN SUM(net_amount) ELSE 0::numeric END AS debit,
               CASE WHEN p_kind = 'credit' THEN 0::numeric ELSE SUM(net_amount) END AS credit
        FROM customer_correction_lines
        WHERE correction_id = new_id AND net_amount > 0
        GROUP BY revenue_account_id
        UNION ALL
        SELECT 1, output_account_id,
               CASE WHEN p_kind = 'credit' THEN 'Output VAT credit' ELSE 'Output VAT charge' END,
               CASE WHEN p_kind = 'credit' THEN SUM(tax_amount) ELSE 0::numeric END,
               CASE WHEN p_kind = 'credit' THEN 0::numeric ELSE SUM(tax_amount) END
        FROM customer_correction_lines
        WHERE correction_id = new_id AND tax_amount > 0
        GROUP BY output_account_id
        UNION ALL
        SELECT 2, receivable,
               CASE WHEN p_kind = 'credit' THEN 'Customer receivable credit' ELSE 'Customer receivable charge' END,
               CASE WHEN p_kind = 'credit' THEN 0::numeric ELSE header_total END,
               CASE WHEN p_kind = 'credit' THEN header_total ELSE 0::numeric END
    ) AS posted_lines
    WHERE debit > 0 OR credit > 0;
    PERFORM post_journal(p_company, new_journal, p_actor, 'cc' || replace(new_journal::text, '-', ''), journal_version);
    IF p_kind = 'credit' THEN
        open_amount := invoice_amount_open(entry.id);
        apply_amount := LEAST(GREATEST(COALESCE(open_amount, 0), 0), header_total);
        IF apply_amount > 0 THEN
            INSERT INTO customer_credit_allocations (
                company_id, correction_id, invoice_id, amount, allocation_date
            ) VALUES (p_company, new_id, entry.id, apply_amount, p_date);
        END IF;
    END IF;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_customer_correction', p_key, fingerprint, new_id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('customer_correction_posted', 'success', p_actor, p_company, new_journal, meaning_text);
    PERFORM set_config('zoom.posting_vertical', '', true);
    correction_id := new_id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_supplier_correction(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_bill uuid,
    p_kind text,
    p_date date,
    p_reference text,
    p_description text,
    p_lines jsonb
) RETURNS TABLE (correction_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    reference_text text;
    description_text text;
    entry supplier_bills%ROWTYPE;
    source supplier_bill_lines%ROWTYPE;
    element jsonb;
    computed jsonb := '[]'::jsonb;
    seen integer[] := ARRAY[]::integer[];
    line_no integer;
    basis_text text;
    qty numeric;
    requested_net numeric;
    slice record;
    db_qty numeric;
    db_net numeric;
    db_tax numeric;
    extra_qty numeric;
    extra_net numeric;
    extra_tax numeric;
    cost_amount numeric;
    payable uuid;
    period_id uuid;
    header_net numeric;
    header_tax numeric;
    header_total numeric;
    assigned text;
    number_kind text;
    journal_kind text;
    meaning_text text;
    new_id uuid;
    new_journal uuid;
    journal_version bigint;
    open_amount numeric;
    apply_amount numeric;
    account_company uuid;
    account_type text;
    account_active boolean;
BEGIN
    reference_text := COALESCE(p_reference, '');
    description_text := COALESCE(p_description, '');
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'correction_text' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_kind NOT IN ('credit', 'additional_charge') THEN
        RAISE EXCEPTION 'correction_kind' USING ERRCODE = '23514';
    END IF;
    IF jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'line_number', item->>'line_number',
        'basis', item->>'basis',
        'quantity', COALESCE(item->>'quantity', ''),
        'net_amount', COALESCE(item->>'net_amount', '')
    ) ORDER BY item->>'line_number'), '[]'::jsonb)
    INTO normalized FROM jsonb_array_elements(p_lines) AS item;
    fingerprint := p_bill::text || '|' || p_kind || '|' || p_date::text || '|'
        || reference_text || '|' || description_text || '|' || normalized::text;
    existing_document := correction_take_idempotency(
        p_company, 'post_supplier_correction', p_key, fingerprint
    );
    IF existing_document IS NOT NULL THEN
        correction_id := existing_document;
        SELECT c.journal_id, c.document_number INTO journal_id, document_number
        FROM supplier_corrections c WHERE c.id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM supplier_bills
    WHERE id = p_bill AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'source_not_posted' USING ERRCODE = '23514';
    END IF;
    IF p_date < entry.bill_date THEN
        RAISE EXCEPTION 'correction_before_source' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('bill-correction:' || entry.id::text, 42));
    PERFORM 1 FROM supplier_corrections WHERE source_bill_id = entry.id FOR UPDATE;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO period_id FROM fiscal_periods
    WHERE company_id = p_company AND state = 'open' AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM organizations
        WHERE id = entry.organization_id AND company_id = p_company AND is_supplier AND active
    ) THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO payable FROM journal_lines
    WHERE journal_id = entry.journal_id AND credit = entry.total LIMIT 1;
    IF payable IS NULL THEN
        RAISE EXCEPTION 'payable_required' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, account_type, active INTO account_company, account_type, account_active
    FROM accounting_accounts WHERE id = payable FOR UPDATE;
    IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'liability' OR NOT account_active THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;
    FOR element IN SELECT item FROM jsonb_array_elements(p_lines) AS item ORDER BY (item->>'line_number')
    LOOP
        IF COALESCE(element->>'line_number', '') !~ '^[0-9]+$' THEN
            RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
        END IF;
        line_no := (element->>'line_number')::integer;
        IF line_no = ANY(seen) THEN
            RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
        END IF;
        seen := array_append(seen, line_no);
        basis_text := element->>'basis';
        SELECT * INTO source FROM supplier_bill_lines
        WHERE bill_id = entry.id AND line_number = line_no FOR UPDATE;
        IF NOT FOUND OR source.tax_rate IS NULL THEN
            RAISE EXCEPTION 'source_not_posted' USING ERRCODE = '23514';
        END IF;
        BEGIN
            qty := NULLIF(element->>'quantity', '')::numeric;
            requested_net := NULLIF(element->>'net_amount', '')::numeric;
        EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END;
        SELECT COALESCE(SUM(l.quantity) FILTER (WHERE l.basis = 'quantity'), 0),
               COALESCE(SUM(l.net_amount), 0), COALESCE(SUM(l.tax_amount), 0)
        INTO db_qty, db_net, db_tax
        FROM supplier_correction_lines l
        JOIN supplier_corrections c ON c.id = l.correction_id
        WHERE l.source_line_id = source.id AND c.kind = p_kind
          AND c.state = 'posted' AND c.reversal_date IS NULL;
        SELECT COALESCE(SUM((item->>'quantity')::numeric) FILTER (WHERE item->>'basis' = 'quantity'), 0),
               COALESCE(SUM((item->>'net_amount')::numeric), 0),
               COALESCE(SUM((item->>'tax_amount')::numeric), 0)
        INTO extra_qty, extra_net, extra_tax
        FROM jsonb_array_elements(computed) AS item
        WHERE item->>'source_line_id' = source.id::text;
        SELECT * INTO slice FROM correction_slice(
            basis_text, qty, requested_net, source.quantity, source.net_amount, source.tax_amount,
            db_qty + extra_qty, db_net + extra_net, db_tax + extra_tax
        );
        IF source.recoverable AND slice.tax_amount > 0 AND source.input_account_id IS NULL THEN
            RAISE EXCEPTION 'input_vat_required' USING ERRCODE = '23514';
        END IF;
        PERFORM assert_purchase_account(p_company, source.account_id, source.classification);
        IF source.input_account_id IS NOT NULL THEN
            SELECT company_id, account_type, active INTO account_company, account_type, account_active
            FROM accounting_accounts WHERE id = source.input_account_id FOR UPDATE;
            IF account_company IS DISTINCT FROM p_company OR account_type IS DISTINCT FROM 'asset' OR NOT account_active THEN
                RAISE EXCEPTION 'input_vat_account' USING ERRCODE = '23514';
            END IF;
        END IF;
        cost_amount := CASE WHEN source.recoverable THEN slice.net_amount ELSE slice.net_amount + slice.tax_amount END;
        computed := computed || jsonb_build_array(jsonb_build_object(
            'source_line_id', source.id, 'line_number', line_no, 'basis', basis_text,
            'description', source.description, 'quantity', slice.quantity,
            'net_amount', slice.net_amount, 'tax_amount', slice.tax_amount,
            'cost_amount', cost_amount, 'tax_code', COALESCE(source.tax_code, ''),
            'tax_treatment', COALESCE(source.tax_treatment, ''), 'tax_rate', source.tax_rate,
            'recoverable', source.recoverable, 'account_id', source.account_id,
            'classification', source.classification, 'input_account_id', source.input_account_id
        ));
    END LOOP;
    SELECT COALESCE(SUM((item->>'net_amount')::numeric), 0),
           COALESCE(SUM((item->>'tax_amount')::numeric), 0)
    INTO header_net, header_tax FROM jsonb_array_elements(computed) AS item;
    header_total := header_net + header_tax;
    IF header_total <= 0 THEN
        RAISE EXCEPTION 'credit_exceeds_remaining' USING ERRCODE = '23514';
    END IF;
    IF p_kind = 'credit' THEN
        number_kind := 'supplier_credit';
        journal_kind := 'supplier_credit';
        meaning_text := 'Supplier credit recorded from the supplier. It reduces purchase cost or the asset, input VAT only where the original line was recoverable, and accounts payable. It does not move cash.';
    ELSE
        number_kind := 'supplier_charge';
        journal_kind := 'supplier_charge';
        meaning_text := 'Supplier additional charge recorded from the supplier. It increases purchase cost or the asset, input VAT only where the original line was recoverable, and accounts payable.';
    END IF;
    assigned := allocate_document_number(p_company, number_kind);
    new_id := gen_random_uuid();
    PERFORM set_config('zoom.posting_vertical', COALESCE(entry.vertical_id::text, ''), true);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left(meaning_text || ' ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, journal_kind, new_id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO supplier_corrections (
        id, company_id, organization_id, source_bill_id, kind, correction_date, reference,
        description, document_number, state, net_total, tax_total, total, journal_id,
        supplier_name, meaning, created_by
    ) VALUES (
        new_id, p_company, entry.organization_id, entry.id, p_kind, p_date, reference_text,
        description_text, assigned, 'posted', header_net, header_tax, header_total, new_journal,
        entry.supplier_name, meaning_text, p_actor
    );
    INSERT INTO supplier_correction_lines (
        correction_id, source_line_id, line_number, basis, description, quantity, net_amount,
        tax_amount, cost_amount, line_total, tax_code, tax_treatment, tax_rate, recoverable,
        account_id, classification, input_account_id
    )
    SELECT new_id, (item->>'source_line_id')::uuid, (item->>'line_number')::integer, item->>'basis',
           item->>'description', (item->>'quantity')::numeric, (item->>'net_amount')::numeric,
           (item->>'tax_amount')::numeric, (item->>'cost_amount')::numeric,
           (item->>'net_amount')::numeric + (item->>'tax_amount')::numeric,
           item->>'tax_code', item->>'tax_treatment', (item->>'tax_rate')::numeric,
           (item->>'recoverable')::boolean, (item->>'account_id')::uuid, item->>'classification',
           NULLIF(item->>'input_account_id', '')::uuid
    FROM jsonb_array_elements(computed) AS item;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_journal, row_number() OVER (ORDER BY sort_key, account_id), account_id,
           line_description, debit, credit
    FROM (
        SELECT 0 AS sort_key, account_id,
               CASE WHEN p_kind = 'credit' THEN 'Purchase credit' ELSE 'Additional purchase charge' END AS line_description,
               CASE WHEN p_kind = 'additional_charge' THEN SUM(cost_amount) ELSE 0::numeric END AS debit,
               CASE WHEN p_kind = 'credit' THEN SUM(cost_amount) ELSE 0::numeric END AS credit
        FROM supplier_correction_lines
        WHERE correction_id = new_id AND cost_amount > 0
        GROUP BY account_id
        UNION ALL
        SELECT 1, input_account_id,
               CASE WHEN p_kind = 'credit' THEN 'Input VAT credit' ELSE 'Input VAT charge' END,
               CASE WHEN p_kind = 'additional_charge' THEN SUM(tax_amount) ELSE 0::numeric END,
               CASE WHEN p_kind = 'credit' THEN SUM(tax_amount) ELSE 0::numeric END
        FROM supplier_correction_lines
        WHERE correction_id = new_id AND recoverable AND tax_amount > 0
        GROUP BY input_account_id
        UNION ALL
        SELECT 2, payable,
               CASE WHEN p_kind = 'credit' THEN 'Accounts payable credit' ELSE 'Accounts payable charge' END,
               CASE WHEN p_kind = 'credit' THEN header_total ELSE 0::numeric END,
               CASE WHEN p_kind = 'additional_charge' THEN header_total ELSE 0::numeric END
    ) AS posted_lines
    WHERE debit > 0 OR credit > 0;
    PERFORM post_journal(p_company, new_journal, p_actor, 'sc' || replace(new_journal::text, '-', ''), journal_version);
    IF p_kind = 'credit' THEN
        open_amount := bill_amount_open(entry.id);
        apply_amount := LEAST(GREATEST(COALESCE(open_amount, 0), 0), header_total);
        IF apply_amount > 0 THEN
            INSERT INTO supplier_credit_allocations (
                company_id, correction_id, bill_id, amount, allocation_date
            ) VALUES (p_company, new_id, entry.id, apply_amount, p_date);
        END IF;
    END IF;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_supplier_correction', p_key, fingerprint, new_id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('supplier_correction_posted', 'success', p_actor, p_company, new_journal, meaning_text);
    PERFORM set_config('zoom.posting_vertical', '', true);
    correction_id := new_id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;
