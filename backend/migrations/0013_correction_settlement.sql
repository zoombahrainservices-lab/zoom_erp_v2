-- Allocations, cash refunds, and reversals for corrections.
-- A refund debits or credits the control account and cash only.

CREATE FUNCTION allocate_customer_credit(
    p_company uuid,
    p_correction uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_allocations jsonb
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    entry customer_corrections%ROWTYPE;
    element jsonb;
    target uuid;
    allocation_amount numeric;
    seen uuid[] := ARRAY[]::uuid[];
    invoice_company uuid;
    invoice_customer uuid;
    invoice_state text;
    open_amount numeric;
    available numeric;
BEGIN
    IF p_date IS NULL OR jsonb_typeof(p_allocations) IS DISTINCT FROM 'array'
       OR jsonb_array_length(p_allocations) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'invoice_id', item->>'invoice_id',
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY item->>'invoice_id'), '[]'::jsonb)
    INTO normalized FROM jsonb_array_elements(p_allocations) AS item;
    fingerprint := p_correction::text || '|' || p_date::text || '|' || normalized::text;
    existing_document := correction_take_idempotency(
        p_company, 'allocate_customer_credit', p_key, fingerprint
    );
    IF existing_document IS NOT NULL THEN
        RETURN existing_document;
    END IF;
    SELECT * INTO entry FROM customer_corrections
    WHERE id = p_correction AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.kind IS DISTINCT FROM 'credit' THEN
        RAISE EXCEPTION 'not_credit' USING ERRCODE = '23514';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'correction_reversed' USING ERRCODE = '23514';
    END IF;
    IF p_date < entry.correction_date THEN
        RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
    END IF;
    FOR element IN SELECT item FROM jsonb_array_elements(p_allocations) AS item ORDER BY item->>'invoice_id'
    LOOP
        target := (element->>'invoice_id')::uuid;
        allocation_amount := (element->>'amount')::numeric;
        IF allocation_amount IS NULL OR allocation_amount <= 0 OR scale(allocation_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF target = ANY(seen) THEN
            RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
        END IF;
        seen := array_append(seen, target);
        SELECT company_id, organization_id, state INTO invoice_company, invoice_customer, invoice_state
        FROM sales_invoices WHERE id = target FOR UPDATE;
        IF invoice_company IS NULL OR invoice_company <> p_company THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        IF invoice_state IS DISTINCT FROM 'issued' OR invoice_customer IS DISTINCT FROM entry.organization_id THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        open_amount := invoice_amount_open(target);
        available := customer_credit_unapplied(entry.id);
        IF allocation_amount > COALESCE(open_amount, 0) THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
        IF allocation_amount > COALESCE(available, 0) THEN
            RAISE EXCEPTION 'allocation_exceeds_credit' USING ERRCODE = '23514';
        END IF;
        INSERT INTO customer_credit_allocations (
            company_id, correction_id, invoice_id, amount, allocation_date
        ) VALUES (p_company, entry.id, target, allocation_amount, p_date);
    END LOOP;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'allocate_customer_credit', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'customer_credit_allocated', 'success', p_actor, p_company, entry.journal_id,
        'customer credit allocated'
    );
    RETURN entry.id;
END;
$$;

CREATE FUNCTION allocate_supplier_credit(
    p_company uuid,
    p_correction uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_allocations jsonb
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    entry supplier_corrections%ROWTYPE;
    element jsonb;
    target uuid;
    allocation_amount numeric;
    seen uuid[] := ARRAY[]::uuid[];
    bill_company uuid;
    bill_supplier uuid;
    bill_state text;
    open_amount numeric;
    available numeric;
BEGIN
    IF p_date IS NULL OR jsonb_typeof(p_allocations) IS DISTINCT FROM 'array'
       OR jsonb_array_length(p_allocations) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'bill_id', item->>'bill_id',
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY item->>'bill_id'), '[]'::jsonb)
    INTO normalized FROM jsonb_array_elements(p_allocations) AS item;
    fingerprint := p_correction::text || '|' || p_date::text || '|' || normalized::text;
    existing_document := correction_take_idempotency(
        p_company, 'allocate_supplier_credit', p_key, fingerprint
    );
    IF existing_document IS NOT NULL THEN
        RETURN existing_document;
    END IF;
    SELECT * INTO entry FROM supplier_corrections
    WHERE id = p_correction AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.kind IS DISTINCT FROM 'credit' THEN
        RAISE EXCEPTION 'not_credit' USING ERRCODE = '23514';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'correction_reversed' USING ERRCODE = '23514';
    END IF;
    IF p_date < entry.correction_date THEN
        RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
    END IF;
    FOR element IN SELECT item FROM jsonb_array_elements(p_allocations) AS item ORDER BY item->>'bill_id'
    LOOP
        target := (element->>'bill_id')::uuid;
        allocation_amount := (element->>'amount')::numeric;
        IF allocation_amount IS NULL OR allocation_amount <= 0 OR scale(allocation_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF target = ANY(seen) THEN
            RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
        END IF;
        seen := array_append(seen, target);
        SELECT company_id, organization_id, state INTO bill_company, bill_supplier, bill_state
        FROM supplier_bills WHERE id = target FOR UPDATE;
        IF bill_company IS NULL OR bill_company <> p_company THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        IF bill_state IS DISTINCT FROM 'posted' OR bill_supplier IS DISTINCT FROM entry.organization_id THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        open_amount := bill_amount_open(target);
        available := supplier_credit_unapplied(entry.id);
        IF allocation_amount > COALESCE(open_amount, 0) THEN
            RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
        END IF;
        IF allocation_amount > COALESCE(available, 0) THEN
            RAISE EXCEPTION 'allocation_exceeds_credit' USING ERRCODE = '23514';
        END IF;
        INSERT INTO supplier_credit_allocations (
            company_id, correction_id, bill_id, amount, allocation_date
        ) VALUES (p_company, entry.id, target, allocation_amount, p_date);
    END LOOP;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'allocate_supplier_credit', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'supplier_credit_allocated', 'success', p_actor, p_company, entry.journal_id,
        'supplier credit allocated'
    );
    RETURN entry.id;
END;
$$;

CREATE FUNCTION reverse_customer_correction(
    p_company uuid,
    p_correction uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_reason text
) RETURNS TABLE (correction_id uuid, journal_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    entry customer_corrections%ROWTYPE;
    reversal uuid;
BEGIN
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_correction::text || '|' || p_date::text || '|' || btrim(p_reason);
    existing_document := correction_take_idempotency(
        p_company, 'reverse_customer_correction', p_key, fingerprint
    );
    IF existing_document IS NOT NULL THEN
        correction_id := existing_document;
        SELECT reversal_journal_id INTO journal_id FROM customer_corrections WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM customer_corrections
    WHERE id = p_correction AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'correction_reversed' USING ERRCODE = '23514';
    END IF;
    SELECT posted.journal_id INTO reversal FROM reverse_journal(
        p_company, entry.journal_id, p_actor, 'cx' || replace(entry.id::text, '-', ''), p_date, btrim(p_reason)
    ) AS posted;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'reverse_customer_correction', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('customer_correction_reversed', 'success', p_actor, p_company, reversal, 'customer correction reversed');
    correction_id := entry.id;
    journal_id := reversal;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION reverse_supplier_correction(
    p_company uuid,
    p_correction uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_reason text
) RETURNS TABLE (correction_id uuid, journal_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    entry supplier_corrections%ROWTYPE;
    reversal uuid;
BEGIN
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_correction::text || '|' || p_date::text || '|' || btrim(p_reason);
    existing_document := correction_take_idempotency(
        p_company, 'reverse_supplier_correction', p_key, fingerprint
    );
    IF existing_document IS NOT NULL THEN
        correction_id := existing_document;
        SELECT reversal_journal_id INTO journal_id FROM supplier_corrections WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM supplier_corrections
    WHERE id = p_correction AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'correction_reversed' USING ERRCODE = '23514';
    END IF;
    SELECT posted.journal_id INTO reversal FROM reverse_journal(
        p_company, entry.journal_id, p_actor, 'sx' || replace(entry.id::text, '-', ''), p_date, btrim(p_reason)
    ) AS posted;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'reverse_supplier_correction', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('supplier_correction_reversed', 'success', p_actor, p_company, reversal, 'supplier correction reversed');
    correction_id := entry.id;
    journal_id := reversal;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_customer_refund(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_reference text,
    p_description text,
    p_applications jsonb
) RETURNS TABLE (refund_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    reference_text text := COALESCE(p_reference, '');
    description_text text := COALESCE(p_description, '');
    element jsonb;
    party organizations%ROWTYPE;
    period_id uuid;
    target uuid;
    application_amount numeric;
    seen uuid[] := ARRAY[]::uuid[];
    total_amount numeric := 0;
    vertical_id uuid;
    vertical_seen boolean := false;
    control_account uuid;
    found_account uuid;
    found_vertical uuid;
    found_party uuid;
    found_date date;
    found_state text;
    available numeric;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    assigned text;
    new_id uuid;
    new_journal uuid;
    journal_version bigint;
    meaning_text text := 'Customer refund. Cash paid to settle an unapplied credit note or unused receipt. It does not change revenue.';
BEGIN
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'correction_text' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF jsonb_typeof(p_applications) IS DISTINCT FROM 'array' OR jsonb_array_length(p_applications) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'correction_id', COALESCE(item->>'correction_id', ''),
        'receipt_id', COALESCE(item->>'receipt_id', ''),
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY COALESCE(item->>'correction_id', ''), COALESCE(item->>'receipt_id', '')), '[]'::jsonb)
    INTO normalized FROM jsonb_array_elements(p_applications) AS item;
    fingerprint := p_organization::text || '|' || p_date::text || '|' || p_cash_account::text
        || '|' || reference_text || '|' || description_text || '|' || normalized::text;
    existing_document := correction_take_idempotency(p_company, 'post_customer_refund', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        refund_id := existing_document;
        SELECT r.journal_id, r.document_number INTO journal_id, document_number
        FROM customer_refunds r WHERE r.id = existing_document;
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
    WHERE id = p_organization AND company_id = p_company FOR UPDATE;
    IF NOT FOUND OR NOT party.is_customer OR NOT party.active THEN
        RAISE EXCEPTION 'not_customer' USING ERRCODE = '23514';
    END IF;
    FOR element IN SELECT item FROM jsonb_array_elements(p_applications) AS item
    LOOP
        application_amount := (element->>'amount')::numeric;
        IF application_amount IS NULL OR application_amount <= 0 OR scale(application_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF COALESCE(element->>'correction_id', '') <> '' AND COALESCE(element->>'receipt_id', '') <> '' THEN
            RAISE EXCEPTION 'refund_target' USING ERRCODE = '23514';
        END IF;
        IF COALESCE(element->>'correction_id', '') <> '' THEN
            target := (element->>'correction_id')::uuid;
            IF target = ANY(seen) THEN
                RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
            END IF;
            seen := array_append(seen, target);
            SELECT c.organization_id, c.vertical_id, c.correction_date, c.state, jl.account_id, customer_credit_unapplied(c.id)
            INTO found_party, found_vertical, found_date, found_state, found_account, available
            FROM customer_corrections c
            JOIN journal_lines jl ON jl.journal_id = c.journal_id AND jl.credit = c.total
            WHERE c.id = target AND c.company_id = p_company AND c.kind = 'credit'
            FOR UPDATE OF c;
            IF found_party IS NULL THEN
                RAISE EXCEPTION 'not_credit' USING ERRCODE = '23514';
            END IF;
        ELSIF COALESCE(element->>'receipt_id', '') <> '' THEN
            target := (element->>'receipt_id')::uuid;
            IF target = ANY(seen) THEN
                RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
            END IF;
            seen := array_append(seen, target);
            SELECT r.organization_id, r.vertical_id, r.receipt_date, r.state, jl.account_id, customer_receipt_unapplied(r.id)
            INTO found_party, found_vertical, found_date, found_state, found_account, available
            FROM customer_receipts r
            JOIN journal_lines jl ON jl.journal_id = r.journal_id AND jl.credit = r.amount
            WHERE r.id = target AND r.company_id = p_company
            FOR UPDATE OF r;
            IF found_party IS NULL THEN
                RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
            END IF;
        ELSE
            RAISE EXCEPTION 'refund_target' USING ERRCODE = '23514';
        END IF;
        IF found_state IS DISTINCT FROM 'posted' OR found_party IS DISTINCT FROM p_organization THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        IF p_date < found_date THEN
            RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
        END IF;
        IF application_amount > COALESCE(available, 0) THEN
            RAISE EXCEPTION 'refund_exceeds_credit' USING ERRCODE = '23514';
        END IF;
        IF NOT vertical_seen THEN
            vertical_id := found_vertical;
            control_account := found_account;
            vertical_seen := true;
        ELSIF vertical_id IS DISTINCT FROM found_vertical THEN
            RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
        ELSIF control_account IS DISTINCT FROM found_account THEN
            RAISE EXCEPTION 'refund_account' USING ERRCODE = '23514';
        END IF;
        total_amount := total_amount + application_amount;
    END LOOP;
    SELECT company_id, account_type, active INTO cash_company, cash_type, cash_active
    FROM accounting_accounts WHERE id = p_cash_account FOR UPDATE;
    IF cash_company IS DISTINCT FROM p_company OR cash_type IS DISTINCT FROM 'asset'
       OR NOT cash_active OR p_cash_account = control_account THEN
        RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
    END IF;
    assigned := allocate_document_number(p_company, 'customer_refund');
    new_id := gen_random_uuid();
    PERFORM set_config('zoom.posting_vertical', COALESCE(vertical_id::text, ''), true);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left('Customer refund ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'customer_refund', new_id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_journal, 1, control_account, 'Customer receivable refund', total_amount, 0),
        (new_journal, 2, p_cash_account, 'Customer refund', 0, total_amount);
    PERFORM post_journal(p_company, new_journal, p_actor, 'rf' || replace(new_journal::text, '-', ''), journal_version);
    INSERT INTO customer_refunds (
        id, company_id, organization_id, refund_date, cash_account_id, amount, reference,
        description, document_number, state, journal_id, customer_name, meaning, created_by
    ) VALUES (
        new_id, p_company, p_organization, p_date, p_cash_account, total_amount, reference_text,
        description_text, assigned, 'posted', new_journal, party.name, meaning_text, p_actor
    );
    INSERT INTO customer_refund_applications (company_id, refund_id, correction_id, receipt_id, amount)
    SELECT p_company, new_id,
           NULLIF(item->>'correction_id', '')::uuid,
           NULLIF(item->>'receipt_id', '')::uuid,
           (item->>'amount')::numeric
    FROM jsonb_array_elements(p_applications) AS item;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_customer_refund', p_key, fingerprint, new_id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('customer_refund_posted', 'success', p_actor, p_company, new_journal, meaning_text);
    PERFORM set_config('zoom.posting_vertical', '', true);
    refund_id := new_id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION post_supplier_refund(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_organization uuid,
    p_date date,
    p_cash_account uuid,
    p_reference text,
    p_description text,
    p_applications jsonb
) RETURNS TABLE (refund_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
    existing_document uuid;
    fingerprint text;
    normalized jsonb;
    reference_text text := COALESCE(p_reference, '');
    description_text text := COALESCE(p_description, '');
    element jsonb;
    party organizations%ROWTYPE;
    period_id uuid;
    target uuid;
    application_amount numeric;
    seen uuid[] := ARRAY[]::uuid[];
    total_amount numeric := 0;
    vertical_id uuid;
    vertical_seen boolean := false;
    control_account uuid;
    found_account uuid;
    found_vertical uuid;
    found_party uuid;
    found_date date;
    found_state text;
    found_role text;
    available numeric;
    cash_company uuid;
    cash_type text;
    cash_active boolean;
    assigned text;
    new_id uuid;
    new_journal uuid;
    journal_version bigint;
    meaning_text text := 'Supplier refund. Cash received to settle an unapplied supplier credit or unused payment. It does not change cost.';
BEGIN
    IF char_length(reference_text) > 80 OR char_length(description_text) > 200 THEN
        RAISE EXCEPTION 'correction_text' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF jsonb_typeof(p_applications) IS DISTINCT FROM 'array' OR jsonb_array_length(p_applications) = 0 THEN
        RAISE EXCEPTION 'no_lines' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'correction_id', COALESCE(item->>'correction_id', ''),
        'payment_id', COALESCE(item->>'payment_id', ''),
        'amount', sales_money_text((item->>'amount')::numeric)
    ) ORDER BY COALESCE(item->>'correction_id', ''), COALESCE(item->>'payment_id', '')), '[]'::jsonb)
    INTO normalized FROM jsonb_array_elements(p_applications) AS item;
    fingerprint := p_organization::text || '|' || p_date::text || '|' || p_cash_account::text
        || '|' || reference_text || '|' || description_text || '|' || normalized::text;
    existing_document := correction_take_idempotency(p_company, 'post_supplier_refund', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        refund_id := existing_document;
        SELECT r.journal_id, r.document_number INTO journal_id, document_number
        FROM supplier_refunds r WHERE r.id = existing_document;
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
    WHERE id = p_organization AND company_id = p_company FOR UPDATE;
    IF NOT FOUND OR NOT party.is_supplier OR NOT party.active THEN
        RAISE EXCEPTION 'not_supplier' USING ERRCODE = '23514';
    END IF;
    FOR element IN SELECT item FROM jsonb_array_elements(p_applications) AS item
    LOOP
        application_amount := (element->>'amount')::numeric;
        IF application_amount IS NULL OR application_amount <= 0 OR scale(application_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        IF COALESCE(element->>'correction_id', '') <> '' THEN
            target := (element->>'correction_id')::uuid;
            IF target = ANY(seen) THEN
                RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
            END IF;
            seen := array_append(seen, target);
            SELECT c.organization_id, c.vertical_id, c.correction_date, c.state, jl.account_id,
                   supplier_credit_unapplied(c.id), NULL::text
            INTO found_party, found_vertical, found_date, found_state, found_account, available, found_role
            FROM supplier_corrections c
            JOIN journal_lines jl ON jl.journal_id = c.journal_id AND jl.debit = c.total
            WHERE c.id = target AND c.company_id = p_company AND c.kind = 'credit'
            FOR UPDATE OF c;
            IF found_party IS NULL THEN
                RAISE EXCEPTION 'not_credit' USING ERRCODE = '23514';
            END IF;
        ELSIF COALESCE(element->>'payment_id', '') <> '' THEN
            target := (element->>'payment_id')::uuid;
            IF target = ANY(seen) THEN
                RAISE EXCEPTION 'duplicate_line' USING ERRCODE = '23514';
            END IF;
            seen := array_append(seen, target);
            SELECT p.organization_id, p.vertical_id, p.payment_date, p.state, jl.account_id,
                   supplier_payment_unapplied(p.id), p.liability_role
            INTO found_party, found_vertical, found_date, found_state, found_account, available, found_role
            FROM supplier_payments p
            JOIN journal_lines jl ON jl.journal_id = p.journal_id AND jl.debit = p.amount
            WHERE p.id = target AND p.company_id = p_company
            FOR UPDATE OF p;
            IF found_party IS NULL THEN
                RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
            END IF;
            IF found_role IS DISTINCT FROM 'accounts_payable' THEN
                RAISE EXCEPTION 'reimbursement_unchanged' USING ERRCODE = '23514';
            END IF;
        ELSE
            RAISE EXCEPTION 'refund_target' USING ERRCODE = '23514';
        END IF;
        IF found_state IS DISTINCT FROM 'posted' OR found_party IS DISTINCT FROM p_organization THEN
            RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
        END IF;
        IF p_date < found_date THEN
            RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
        END IF;
        IF application_amount > COALESCE(available, 0) THEN
            RAISE EXCEPTION 'refund_exceeds_credit' USING ERRCODE = '23514';
        END IF;
        IF NOT vertical_seen THEN
            vertical_id := found_vertical;
            control_account := found_account;
            vertical_seen := true;
        ELSIF vertical_id IS DISTINCT FROM found_vertical THEN
            RAISE EXCEPTION 'allocation_vertical' USING ERRCODE = '23514';
        ELSIF control_account IS DISTINCT FROM found_account THEN
            RAISE EXCEPTION 'refund_account' USING ERRCODE = '23514';
        END IF;
        total_amount := total_amount + application_amount;
    END LOOP;
    SELECT company_id, account_type, active INTO cash_company, cash_type, cash_active
    FROM accounting_accounts WHERE id = p_cash_account FOR UPDATE;
    IF cash_company IS DISTINCT FROM p_company OR cash_type IS DISTINCT FROM 'asset'
       OR NOT cash_active OR p_cash_account = control_account THEN
        RAISE EXCEPTION 'cash_account' USING ERRCODE = '23514';
    END IF;
    assigned := allocate_document_number(p_company, 'supplier_refund');
    new_id := gen_random_uuid();
    PERFORM set_config('zoom.posting_vertical', COALESCE(vertical_id::text, ''), true);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, left('Supplier refund ' || assigned, 200), left(assigned, 40),
        'draft', p_actor, 'supplier_refund', new_id
    ) RETURNING id, version INTO new_journal, journal_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_journal, 1, p_cash_account, 'Supplier refund', total_amount, 0),
        (new_journal, 2, control_account, 'Accounts payable refund', 0, total_amount);
    PERFORM post_journal(p_company, new_journal, p_actor, 'sr' || replace(new_journal::text, '-', ''), journal_version);
    INSERT INTO supplier_refunds (
        id, company_id, organization_id, refund_date, cash_account_id, amount, reference,
        description, document_number, state, journal_id, supplier_name, meaning, created_by
    ) VALUES (
        new_id, p_company, p_organization, p_date, p_cash_account, total_amount, reference_text,
        description_text, assigned, 'posted', new_journal, party.name, meaning_text, p_actor
    );
    INSERT INTO supplier_refund_applications (company_id, refund_id, correction_id, payment_id, amount)
    SELECT p_company, new_id,
           NULLIF(item->>'correction_id', '')::uuid,
           NULLIF(item->>'payment_id', '')::uuid,
           (item->>'amount')::numeric
    FROM jsonb_array_elements(p_applications) AS item;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'post_supplier_refund', p_key, fingerprint, new_id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES ('supplier_refund_posted', 'success', p_actor, p_company, new_journal, meaning_text);
    PERFORM set_config('zoom.posting_vertical', '', true);
    refund_id := new_id;
    journal_id := new_journal;
    document_number := assigned;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION reverse_customer_refund(
    p_company uuid, p_refund uuid, p_actor uuid, p_key text, p_date date, p_reason text
) RETURNS TABLE (refund_id uuid, journal_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    entry customer_refunds%ROWTYPE;
    reversal uuid;
BEGIN
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_refund::text || '|' || p_date::text || '|' || btrim(p_reason);
    existing_document := correction_take_idempotency(p_company, 'reverse_customer_refund', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        refund_id := existing_document;
        SELECT reversal_journal_id INTO journal_id FROM customer_refunds WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM customer_refunds WHERE id = p_refund AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'correction_reversed' USING ERRCODE = '23514';
    END IF;
    SELECT posted.journal_id INTO reversal FROM reverse_journal(
        p_company, entry.journal_id, p_actor, 'ry' || replace(entry.id::text, '-', ''), p_date, btrim(p_reason)
    ) AS posted;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'reverse_customer_refund', p_key, fingerprint, entry.id);
    refund_id := entry.id;
    journal_id := reversal;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION reverse_supplier_refund(
    p_company uuid, p_refund uuid, p_actor uuid, p_key text, p_date date, p_reason text
) RETURNS TABLE (refund_id uuid, journal_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    entry supplier_refunds%ROWTYPE;
    reversal uuid;
BEGIN
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_refund::text || '|' || p_date::text || '|' || btrim(p_reason);
    existing_document := correction_take_idempotency(p_company, 'reverse_supplier_refund', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        refund_id := existing_document;
        SELECT reversal_journal_id INTO journal_id FROM supplier_refunds WHERE id = existing_document;
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO entry FROM supplier_refunds WHERE id = p_refund AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'correction_reversed' USING ERRCODE = '23514';
    END IF;
    SELECT posted.journal_id INTO reversal FROM reverse_journal(
        p_company, entry.journal_id, p_actor, 'sy' || replace(entry.id::text, '-', ''), p_date, btrim(p_reason)
    ) AS posted;
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'reverse_supplier_refund', p_key, fingerprint, entry.id);
    refund_id := entry.id;
    journal_id := reversal;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION apply_customer_receipt(
    p_company uuid, p_receipt uuid, p_actor uuid, p_key text, p_date date, p_correction uuid, p_amount numeric
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    receipt customer_receipts%ROWTYPE;
    charge customer_corrections%ROWTYPE;
BEGIN
    IF p_date IS NULL OR p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_receipt::text || '|' || p_correction::text || '|' || p_date::text || '|' || sales_money_text(p_amount);
    existing_document := correction_take_idempotency(p_company, 'apply_customer_receipt', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        RETURN existing_document;
    END IF;
    SELECT * INTO receipt FROM customer_receipts WHERE id = p_receipt AND company_id = p_company FOR UPDATE;
    SELECT * INTO charge FROM customer_corrections WHERE id = p_correction AND company_id = p_company FOR UPDATE;
    IF receipt.id IS NULL OR charge.id IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF receipt.state IS DISTINCT FROM 'posted' OR charge.state IS DISTINCT FROM 'posted'
       OR charge.kind IS DISTINCT FROM 'additional_charge' THEN
        RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
    END IF;
    IF receipt.organization_id IS DISTINCT FROM charge.organization_id THEN
        RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
    END IF;
    IF p_date < receipt.receipt_date OR p_date < charge.correction_date THEN
        RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
    END IF;
    IF p_amount > COALESCE(customer_charge_open(charge.id), 0)
       OR p_amount > COALESCE(customer_receipt_unapplied(receipt.id), 0) THEN
        RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
    END IF;
    INSERT INTO receipt_allocations (
        company_id, receipt_id, correction_id, amount, allocation_date
    ) VALUES (p_company, receipt.id, charge.id, p_amount, p_date);
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'apply_customer_receipt', p_key, fingerprint, receipt.id);
    RETURN receipt.id;
END;
$$;

CREATE FUNCTION apply_supplier_payment(
    p_company uuid, p_payment uuid, p_actor uuid, p_key text, p_date date, p_correction uuid, p_amount numeric
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    payment supplier_payments%ROWTYPE;
    charge supplier_corrections%ROWTYPE;
BEGIN
    IF p_date IS NULL OR p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_payment::text || '|' || p_correction::text || '|' || p_date::text || '|' || sales_money_text(p_amount);
    existing_document := correction_take_idempotency(p_company, 'apply_supplier_payment', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        RETURN existing_document;
    END IF;
    SELECT * INTO payment FROM supplier_payments WHERE id = p_payment AND company_id = p_company FOR UPDATE;
    SELECT * INTO charge FROM supplier_corrections WHERE id = p_correction AND company_id = p_company FOR UPDATE;
    IF payment.id IS NULL OR charge.id IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF payment.liability_role IS DISTINCT FROM 'accounts_payable' THEN
        RAISE EXCEPTION 'reimbursement_unchanged' USING ERRCODE = '23514';
    END IF;
    IF payment.state IS DISTINCT FROM 'posted' OR charge.state IS DISTINCT FROM 'posted'
       OR charge.kind IS DISTINCT FROM 'additional_charge' THEN
        RAISE EXCEPTION 'allocation_direction' USING ERRCODE = '23514';
    END IF;
    IF payment.organization_id IS DISTINCT FROM charge.organization_id THEN
        RAISE EXCEPTION 'allocation_customer' USING ERRCODE = '23514';
    END IF;
    IF p_date < payment.payment_date OR p_date < charge.correction_date THEN
        RAISE EXCEPTION 'allocation_date' USING ERRCODE = '23514';
    END IF;
    IF p_amount > COALESCE(supplier_charge_open(charge.id), 0)
       OR p_amount > COALESCE(supplier_payment_unapplied(payment.id), 0) THEN
        RAISE EXCEPTION 'allocation_exceeds_invoice' USING ERRCODE = '23514';
    END IF;
    INSERT INTO supplier_payment_allocations (
        company_id, payment_id, correction_id, amount, allocation_date
    ) VALUES (p_company, payment.id, charge.id, p_amount, p_date);
    INSERT INTO correction_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'apply_supplier_payment', p_key, fingerprint, payment.id);
    RETURN payment.id;
END;
$$;

REVOKE ALL ON FUNCTION correction_slice(text, numeric, numeric, numeric, numeric, numeric, numeric, numeric, numeric) FROM PUBLIC;
REVOKE ALL ON FUNCTION correction_take_idempotency(uuid, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION invoice_amount_open(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION invoice_open_as_of(uuid, date) FROM PUBLIC;
REVOKE ALL ON FUNCTION customer_credit_unapplied(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION customer_receipt_unapplied(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION customer_charge_open(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION bill_amount_open(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION bill_open_as_of(uuid, date) FROM PUBLIC;
REVOKE ALL ON FUNCTION supplier_credit_unapplied(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION supplier_payment_unapplied(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION supplier_charge_open(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_customer_correction(uuid, uuid, text, uuid, text, date, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_supplier_correction(uuid, uuid, text, uuid, text, date, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION allocate_customer_credit(uuid, uuid, uuid, text, date, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION allocate_supplier_credit(uuid, uuid, uuid, text, date, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_customer_correction(uuid, uuid, uuid, text, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_supplier_correction(uuid, uuid, uuid, text, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_customer_refund(uuid, uuid, text, uuid, date, uuid, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_supplier_refund(uuid, uuid, text, uuid, date, uuid, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_customer_refund(uuid, uuid, uuid, text, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_supplier_refund(uuid, uuid, uuid, text, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION apply_customer_receipt(uuid, uuid, uuid, text, date, uuid, numeric) FROM PUBLIC;
REVOKE ALL ON FUNCTION apply_supplier_payment(uuid, uuid, uuid, text, date, uuid, numeric) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION invoice_open_as_of(uuid, date) TO zoom_app;
GRANT EXECUTE ON FUNCTION bill_open_as_of(uuid, date) TO zoom_app;
GRANT EXECUTE ON FUNCTION customer_credit_unapplied(uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION customer_receipt_unapplied(uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION customer_charge_open(uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION supplier_credit_unapplied(uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION supplier_payment_unapplied(uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION supplier_charge_open(uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_customer_correction(uuid, uuid, text, uuid, text, date, text, text, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_supplier_correction(uuid, uuid, text, uuid, text, date, text, text, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION allocate_customer_credit(uuid, uuid, uuid, text, date, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION allocate_supplier_credit(uuid, uuid, uuid, text, date, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION reverse_customer_correction(uuid, uuid, uuid, text, date, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION reverse_supplier_correction(uuid, uuid, uuid, text, date, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_customer_refund(uuid, uuid, text, uuid, date, uuid, text, text, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_supplier_refund(uuid, uuid, text, uuid, date, uuid, text, text, jsonb) TO zoom_app;
GRANT EXECUTE ON FUNCTION reverse_customer_refund(uuid, uuid, uuid, text, date, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION reverse_supplier_refund(uuid, uuid, uuid, text, date, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION apply_customer_receipt(uuid, uuid, uuid, text, date, uuid, numeric) TO zoom_app;
GRANT EXECUTE ON FUNCTION apply_supplier_payment(uuid, uuid, uuid, text, date, uuid, numeric) TO zoom_app;

GRANT SELECT ON
    customer_corrections,
    customer_correction_lines,
    customer_credit_allocations,
    customer_refunds,
    customer_refund_applications,
    supplier_corrections,
    supplier_correction_lines,
    supplier_credit_allocations,
    supplier_refunds,
    supplier_refund_applications,
    correction_idempotency_keys
TO zoom_app;
