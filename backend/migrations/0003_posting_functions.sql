-- Qualify journal line columns inside the posting functions.
-- Output names such as journal_id otherwise clash with journal_lines.journal_id.
CREATE OR REPLACE FUNCTION post_journal(
    p_company uuid,
    p_journal uuid,
    p_actor uuid,
    p_key text,
    p_version bigint
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_id uuid;
    existing_fp text;
    fingerprint text;
    entry journals%ROWTYPE;
    period_id uuid;
    new_number bigint;
    line_count integer;
    debit_total numeric;
    credit_total numeric;
    bad_lines integer;
BEGIN
    IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,80}$' THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_journal::text || '|' || p_version::text;

    SELECT * INTO entry
    FROM journals
    WHERE id = p_journal AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;

    SELECT keys.journal_id, keys.request_fingerprint
    INTO existing_id, existing_fp
    FROM ledger_idempotency_keys keys
    WHERE keys.company_id = p_company
      AND keys.action = 'post_journal'
      AND keys.idempotency_key = p_key;
    IF FOUND THEN
        IF existing_fp IS DISTINCT FROM fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        journal_id := existing_id;
        SELECT journals.posted_number, journals.state
        INTO posted_number, journal_state
        FROM journals
        WHERE id = existing_id;
        RETURN NEXT;
        RETURN;
    END IF;

    IF entry.state IS DISTINCT FROM 'draft' THEN
        RAISE EXCEPTION 'already_posted' USING ERRCODE = '23514';
    END IF;
    IF entry.version IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'stale_version' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;
    IF entry.accounting_date IS NULL OR char_length(btrim(entry.description)) = 0 THEN
        RAISE EXCEPTION 'journal_incomplete' USING ERRCODE = '23514';
    END IF;

    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company
      AND state = 'open'
      AND entry.accounting_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;

    PERFORM accounting_accounts.id
    FROM accounting_accounts
    JOIN journal_lines ON journal_lines.account_id = accounting_accounts.id
    WHERE journal_lines.journal_id = entry.id
    FOR UPDATE OF accounting_accounts;

    SELECT COUNT(*),
           COALESCE(SUM(debit), 0),
           COALESCE(SUM(credit), 0),
           COUNT(*) FILTER (
               WHERE NOT ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0))
           )
    INTO line_count, debit_total, credit_total, bad_lines
    FROM journal_lines
    WHERE journal_lines.journal_id = entry.id;
    IF line_count < 2 OR bad_lines > 0 OR debit_total <> credit_total OR debit_total <= 0 THEN
        RAISE EXCEPTION 'unbalanced_journal' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM journal_lines
        JOIN accounting_accounts ON accounting_accounts.id = journal_lines.account_id
        WHERE journal_lines.journal_id = entry.id
          AND (NOT accounting_accounts.active OR accounting_accounts.company_id <> p_company)
    ) THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;

    INSERT INTO journal_number_counters AS counters (company_id, last_number)
    VALUES (p_company, 1)
    ON CONFLICT (company_id) DO UPDATE
    SET last_number = counters.last_number + 1
    RETURNING last_number INTO new_number;

    UPDATE journals
    SET state = 'posted',
        posted_number = new_number,
        posted_by = p_actor,
        posted_at = now(),
        version = version + 1,
        updated_at = now()
    WHERE id = entry.id AND state = 'draft';

    UPDATE accounting_accounts
    SET classification_locked = true,
        updated_at = now()
    WHERE id IN (SELECT account_id FROM journal_lines WHERE journal_lines.journal_id = entry.id);

    INSERT INTO ledger_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, journal_id
    ) VALUES (p_company, 'post_journal', p_key, fingerprint, entry.id);

    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'journal_posted', 'success', p_actor, p_company, entry.id, 'journal posted'
    );

    journal_id := entry.id;
    posted_number := new_number;
    journal_state := 'posted';
    RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION reverse_journal(
    p_company uuid,
    p_journal uuid,
    p_actor uuid,
    p_key text,
    p_date date,
    p_reason text
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing_id uuid;
    existing_fp text;
    fingerprint text;
    original journals%ROWTYPE;
    period_id uuid;
    new_id uuid;
    new_number bigint;
BEGIN
    IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,80}$' THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) = 0 OR char_length(p_reason) > 200 THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    fingerprint := p_journal::text || '|' || p_date::text || '|' || btrim(p_reason);

    SELECT * INTO original
    FROM journals
    WHERE id = p_journal AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;

    SELECT keys.journal_id, keys.request_fingerprint
    INTO existing_id, existing_fp
    FROM ledger_idempotency_keys keys
    WHERE keys.company_id = p_company
      AND keys.action = 'reverse_journal'
      AND keys.idempotency_key = p_key;
    IF FOUND THEN
        IF existing_fp IS DISTINCT FROM fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        journal_id := existing_id;
        SELECT journals.posted_number, journals.state
        INTO posted_number, journal_state
        FROM journals
        WHERE id = existing_id;
        RETURN NEXT;
        RETURN;
    END IF;

    IF original.state IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'journal_not_posted' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM journals
        WHERE reversal_of_journal_id = original.id
          AND state = 'posted'
    ) THEN
        RAISE EXCEPTION 'already_reversed' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = p_company) THEN
        RAISE EXCEPTION 'settings_required' USING ERRCODE = '23514';
    END IF;

    SELECT id INTO period_id
    FROM fiscal_periods
    WHERE company_id = p_company
      AND state = 'open'
      AND p_date BETWEEN starts_on AND ends_on
    FOR UPDATE;
    IF period_id IS NULL THEN
        RAISE EXCEPTION 'period_not_open' USING ERRCODE = '23514';
    END IF;

    INSERT INTO journal_number_counters AS counters (company_id, last_number)
    VALUES (p_company, 1)
    ON CONFLICT (company_id) DO UPDATE
    SET last_number = counters.last_number + 1
    RETURNING last_number INTO new_number;

    INSERT INTO journals (
        company_id,
        accounting_date,
        description,
        reference,
        state,
        created_by,
        posted_number,
        posted_by,
        posted_at,
        reversal_of_journal_id,
        reversal_reason
    ) VALUES (
        p_company,
        p_date,
        btrim(p_reason),
        'Reversal of ' || original.posted_number::text,
        'posted',
        p_actor,
        new_number,
        p_actor,
        now(),
        original.id,
        btrim(p_reason)
    ) RETURNING id INTO new_id;

    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    SELECT new_id, line_number, account_id, description, credit, debit
    FROM journal_lines
    WHERE journal_lines.journal_id = original.id
    ORDER BY line_number;

    INSERT INTO ledger_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, journal_id
    ) VALUES (p_company, 'reverse_journal', p_key, fingerprint, new_id);

    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'journal_reversed', 'success', p_actor, p_company, new_id, 'journal reversed'
    );

    journal_id := new_id;
    posted_number := new_number;
    journal_state := 'posted';
    RETURN NEXT;
END;
$$;
