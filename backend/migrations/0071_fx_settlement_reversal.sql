-- A receipt, supplier payment, or direct expense owns its cash journal and its
-- exchange journal. Generic journal reversal must not reverse only one of them.
-- Exchange journals posted before this migration have a null source kind, so
-- the link is the document's journal_id or fx_journal_id.
-- Earlier one-sided reversals are listed for review and are not rewritten.

CREATE FUNCTION settlement_journal_owner(p_journal uuid)
RETURNS TABLE (document_kind text, document_id uuid)
LANGUAGE sql
STABLE
SET search_path = public
AS $$
    SELECT owner.document_kind, owner.document_id
    FROM (
        SELECT 'customer_receipt'::text AS document_kind, id AS document_id
        FROM customer_receipts
        WHERE journal_id = p_journal OR fx_journal_id = p_journal
        UNION ALL
        SELECT 'supplier_payment', id
        FROM supplier_payments
        WHERE journal_id = p_journal OR fx_journal_id = p_journal
        UNION ALL
        SELECT 'direct_expense', id
        FROM direct_expenses
        WHERE journal_id = p_journal OR fx_journal_id = p_journal
    ) AS owner
    LIMIT 1;
$$;

CREATE FUNCTION settlement_one_sided_reversals(p_company uuid DEFAULT NULL)
RETURNS TABLE (
    document_kind text,
    document_id uuid,
    document_state text,
    cash_journal_id uuid,
    fx_journal_id uuid,
    cash_reversed boolean,
    fx_reversed boolean
)
LANGUAGE sql
STABLE
SET search_path = public
AS $$
    WITH docs AS (
        SELECT 'customer_receipt'::text AS document_kind,
               id AS document_id,
               state AS document_state,
               journal_id AS cash_journal_id,
               fx_journal_id,
               company_id
        FROM customer_receipts
        WHERE fx_journal_id IS NOT NULL
        UNION ALL
        SELECT 'supplier_payment', id, state, journal_id, fx_journal_id, company_id
        FROM supplier_payments
        WHERE fx_journal_id IS NOT NULL
        UNION ALL
        SELECT 'direct_expense', id, state, journal_id, fx_journal_id, company_id
        FROM direct_expenses
        WHERE fx_journal_id IS NOT NULL
    ),
    marked AS (
        SELECT docs.document_kind,
               docs.document_id,
               docs.document_state,
               docs.cash_journal_id,
               docs.fx_journal_id,
               EXISTS (
                   SELECT 1 FROM journals reversal
                   WHERE reversal.reversal_of_journal_id = docs.cash_journal_id
                     AND reversal.state = 'posted'
               ) AS cash_reversed,
               EXISTS (
                   SELECT 1 FROM journals reversal
                   WHERE reversal.reversal_of_journal_id = docs.fx_journal_id
                     AND reversal.state = 'posted'
               ) AS fx_reversed
        FROM docs
        WHERE p_company IS NULL OR docs.company_id = p_company
    )
    SELECT document_kind, document_id, document_state, cash_journal_id, fx_journal_id,
           cash_reversed, fx_reversed
    FROM marked
    WHERE cash_reversed IS DISTINCT FROM fx_reversed;
$$;

CREATE FUNCTION reject_generic_settlement_reversal() RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
    IF NEW.reversal_of_journal_id IS NULL OR NEW.state IS DISTINCT FROM 'posted' THEN
        RETURN NEW;
    END IF;
    IF current_setting('zoom.allow_settlement_reversal', true) = '1' THEN
        RETURN NEW;
    END IF;
    IF EXISTS (
        SELECT 1 FROM settlement_journal_owner(NEW.reversal_of_journal_id)
    ) THEN
        RAISE EXCEPTION 'settlement_journal_owned' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER reject_generic_settlement_reversal
BEFORE INSERT ON journals
FOR EACH ROW
EXECUTE FUNCTION reject_generic_settlement_reversal();

CREATE OR REPLACE FUNCTION reverse_customer_receipt(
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
    PERFORM set_config('zoom.allow_settlement_reversal', '1', true);
    internal_key := 'rr' || replace(entry.id::text, '-', '');
    SELECT posted.journal_id INTO reversal
    FROM reverse_journal(p_company, entry.journal_id, p_actor, internal_key, p_date, btrim(p_reason)) AS posted;
    IF entry.fx_journal_id IS NOT NULL THEN
        PERFORM posted.journal_id
        FROM reverse_journal(
            p_company,
            entry.fx_journal_id,
            p_actor,
            'fxr' || replace(entry.id::text, '-', ''),
            p_date,
            btrim(p_reason)
        ) AS posted;
    END IF;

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

CREATE OR REPLACE FUNCTION reverse_supplier_payment(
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
    PERFORM set_config('zoom.allow_settlement_reversal', '1', true);
    internal_key := 'rp' || replace(entry.id::text, '-', '');
    SELECT reversed.journal_id INTO reversal
    FROM reverse_journal(p_company, entry.journal_id, p_actor, internal_key, p_date, btrim(p_reason)) AS reversed;
    IF entry.fx_journal_id IS NOT NULL THEN
        PERFORM reversed.journal_id
        FROM reverse_journal(
            p_company,
            entry.fx_journal_id,
            p_actor,
            'fxp' || replace(entry.id::text, '-', ''),
            p_date,
            btrim(p_reason)
        ) AS reversed;
    END IF;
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

CREATE OR REPLACE FUNCTION reverse_direct_expense(
    p_company uuid,
    p_expense uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_reason text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_document uuid;
    fingerprint text;
    entry direct_expenses%ROWTYPE;
    reversal uuid;
    internal_key text;
BEGIN
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_expense::text || '|' || p_date::text || '|' || btrim(p_reason);
    existing_document := purchase_take_idempotency(p_company, 'reverse_expense', p_key, fingerprint);
    IF existing_document IS NOT NULL THEN
        RETURN existing_document;
    END IF;
    SELECT * INTO entry
    FROM direct_expenses
    WHERE id = p_expense AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF entry.state = 'reversed' THEN
        RETURN entry.id;
    END IF;
    IF entry.state IS DISTINCT FROM 'posted' OR entry.journal_id IS NULL THEN
        RAISE EXCEPTION 'expense_not_posted' USING ERRCODE = '23514';
    END IF;
    IF journal_is_bank_matched(entry.journal_id)
       OR (entry.fx_journal_id IS NOT NULL AND journal_is_bank_matched(entry.fx_journal_id)) THEN
        RAISE EXCEPTION 'bank_matched' USING ERRCODE = '23514';
    END IF;
    PERFORM set_config('zoom.allow_expense_reversal', '1', true);
    PERFORM set_config('zoom.allow_settlement_reversal', '1', true);
    internal_key := 're' || replace(entry.id::text, '-', '');
    SELECT posted.journal_id INTO reversal
    FROM reverse_journal(p_company, entry.journal_id, p_actor, internal_key, p_date, btrim(p_reason)) AS posted;
    IF entry.fx_journal_id IS NOT NULL THEN
        PERFORM posted.journal_id
        FROM reverse_journal(
            p_company,
            entry.fx_journal_id,
            p_actor,
            'fxe' || replace(entry.id::text, '-', ''),
            p_date,
            btrim(p_reason)
        ) AS posted;
        UPDATE direct_expenses
        SET fx_reversal_journal_id = (
            SELECT id FROM journals
            WHERE reversal_of_journal_id = entry.fx_journal_id AND state = 'posted'
            ORDER BY posted_at DESC
            LIMIT 1
        )
        WHERE id = entry.id;
    END IF;
    INSERT INTO purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'reverse_expense', p_key, fingerprint, entry.id);
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, document_kind, document_id, detail
    ) VALUES (
        'direct_expense_reversed', 'success', p_actor, p_company, reversal,
        'direct_expense', entry.id, 'posted expense reversed'
    );
    RETURN entry.id;
END;
$$;

REVOKE ALL ON FUNCTION settlement_journal_owner(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION settlement_one_sided_reversals(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION reject_generic_settlement_reversal() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION settlement_journal_owner(uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION settlement_one_sided_reversals(uuid) TO zoom_app;
