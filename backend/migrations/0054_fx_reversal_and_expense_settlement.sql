-- Reversing a receipt or supplier payment also reverses its exchange-difference
-- journal, in the same function. A paid foreign expense can settle at a
-- different rate from the rate that valued the expense.

ALTER TABLE document_currencies
    ADD COLUMN settlement_rate numeric(24, 12),
    ADD COLUMN settlement_rate_date date,
    ADD COLUMN settlement_rate_source text,
    ADD COLUMN settlement_rate_note text;

ALTER TABLE document_currencies
    ADD CONSTRAINT document_currencies_settlement_check CHECK (
        settlement_rate IS NULL
        OR (
            settlement_rate > 0
            AND scale(settlement_rate) <= 12
            AND settlement_rate_date IS NOT NULL
            AND char_length(settlement_rate_source) BETWEEN 3 AND 200
            AND char_length(settlement_rate_note) BETWEEN 3 AND 200
        )
    );

CREATE OR REPLACE FUNCTION document_currencies_lock() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.rates_locked AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'posted_currency_locked' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF OLD.rates_locked AND (
        NEW.currency_code IS DISTINCT FROM OLD.currency_code
        OR NEW.accounting_rate IS DISTINCT FROM OLD.accounting_rate
        OR NEW.vat_rate IS DISTINCT FROM OLD.vat_rate
        OR NEW.rate_date IS DISTINCT FROM OLD.rate_date
        OR NEW.foreign_total IS DISTINCT FROM OLD.foreign_total
        OR NEW.foreign_tax IS DISTINCT FROM OLD.foreign_tax
        OR NEW.tax_point_date IS DISTINCT FROM OLD.tax_point_date
        OR NEW.settlement_rate IS DISTINCT FROM OLD.settlement_rate
        OR NEW.settlement_rate_date IS DISTINCT FROM OLD.settlement_rate_date
        OR NEW.settlement_rate_source IS DISTINCT FROM OLD.settlement_rate_source
        OR NEW.settlement_rate_note IS DISTINCT FROM OLD.settlement_rate_note
    ) THEN
        RAISE EXCEPTION 'posted_currency_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

ALTER TABLE direct_expenses
    ADD COLUMN bhd_paid numeric(20, 3),
    ADD COLUMN fx_journal_id uuid REFERENCES journals (id);

ALTER TABLE direct_expenses
    ADD CONSTRAINT direct_expenses_bhd_paid_check CHECK (
        bhd_paid IS NULL OR (bhd_paid > 0 AND scale(bhd_paid) <= 3)
    );

CREATE FUNCTION record_expense_settlement(
    p_company uuid,
    p_expense uuid,
    p_bhd_paid numeric,
    p_fx_journal uuid
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE direct_expenses
    SET bhd_paid = p_bhd_paid,
        fx_journal_id = p_fx_journal
    WHERE id = p_expense AND company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
END;
$$;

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

REVOKE ALL ON FUNCTION record_expense_settlement(uuid, uuid, numeric, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION record_expense_settlement(uuid, uuid, numeric, uuid) TO zoom_app;
