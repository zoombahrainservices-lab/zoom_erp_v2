-- Manual ledger.
-- Posted journals are changed only by SECURITY DEFINER functions owned by the
-- migration role. zoom_app can edit drafts. Triggers reject posted edits,
-- posted deletes, unbalanced posted journals, overlapping periods, and
-- inactive-account postings. A cross-row balance cannot be a normal CHECK,
-- so post_journal validates the totals and a deferred constraint trigger
-- checks them again at commit. Journal numbers come from a per-company counter
-- row updated with INSERT ... ON CONFLICT, which locks that row. These rules
-- apply to zoom_app. They do not stop the database superuser.

CREATE TABLE accounting_settings (
    company_id uuid PRIMARY KEY REFERENCES companies (id) ON DELETE CASCADE,
    currency_code text NOT NULL DEFAULT 'BHD',
    decimal_places smallint NOT NULL DEFAULT 3,
    created_at timestamptz NOT NULL DEFAULT now(),
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT accounting_settings_currency_check CHECK (currency_code = 'BHD'),
    CONSTRAINT accounting_settings_scale_check CHECK (decimal_places = 3)
);

CREATE TABLE fiscal_periods (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    name text NOT NULL,
    starts_on date NOT NULL,
    ends_on date NOT NULL,
    state text NOT NULL DEFAULT 'open',
    created_at timestamptz NOT NULL DEFAULT now(),
    closed_at timestamptz,
    closed_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT fiscal_periods_name_length CHECK (char_length(btrim(name)) BETWEEN 1 AND 80),
    CONSTRAINT fiscal_periods_dates_check CHECK (ends_on >= starts_on),
    CONSTRAINT fiscal_periods_state_check CHECK (state IN ('open', 'closed')),
    CONSTRAINT fiscal_periods_closed_check CHECK (
        (state = 'open' AND closed_at IS NULL) OR (state = 'closed' AND closed_at IS NOT NULL)
    )
);

CREATE INDEX fiscal_periods_company_idx ON fiscal_periods (company_id, starts_on, ends_on);

CREATE TABLE accounting_accounts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    name text NOT NULL,
    account_type text NOT NULL,
    reporting_category text NOT NULL,
    active boolean NOT NULL DEFAULT true,
    classification_locked boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT accounting_accounts_code_length CHECK (char_length(btrim(code)) BETWEEN 1 AND 20),
    CONSTRAINT accounting_accounts_name_length CHECK (char_length(btrim(name)) BETWEEN 1 AND 120),
    CONSTRAINT accounting_accounts_type_check CHECK (
        account_type IN ('asset', 'liability', 'equity', 'income', 'expense')
    ),
    CONSTRAINT accounting_accounts_category_check CHECK (
        (account_type = 'asset' AND reporting_category = 'asset')
        OR (account_type = 'liability' AND reporting_category = 'liability')
        OR (account_type = 'equity' AND reporting_category = 'equity')
        OR (account_type = 'income' AND reporting_category IN ('revenue', 'other_income'))
        OR (
            account_type = 'expense'
            AND reporting_category IN ('cost_of_sales', 'operating_expense', 'other_expense')
        )
    )
);

CREATE UNIQUE INDEX accounting_accounts_code_key ON accounting_accounts (company_id, lower(code));

CREATE TABLE journals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    accounting_date date,
    description text NOT NULL DEFAULT '',
    reference text,
    state text NOT NULL DEFAULT 'draft',
    version bigint NOT NULL DEFAULT 1,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    posted_number bigint,
    posted_by uuid REFERENCES users (id) ON DELETE SET NULL,
    posted_at timestamptz,
    reversal_of_journal_id uuid REFERENCES journals (id),
    reversal_reason text,
    cancelled_at timestamptz,
    cancelled_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT journals_state_check CHECK (state IN ('draft', 'posted', 'cancelled')),
    CONSTRAINT journals_description_length CHECK (char_length(description) <= 200),
    CONSTRAINT journals_reference_length CHECK (reference IS NULL OR char_length(reference) <= 40),
    CONSTRAINT journals_reason_length CHECK (
        reversal_reason IS NULL OR char_length(reversal_reason) <= 200
    ),
    CONSTRAINT journals_posted_shape_check CHECK (
        (
            state = 'posted'
            AND posted_number IS NOT NULL
            AND posted_at IS NOT NULL
            AND accounting_date IS NOT NULL
            AND char_length(btrim(description)) > 0
        )
        OR (
            state <> 'posted'
            AND posted_number IS NULL
            AND posted_at IS NULL
            AND posted_by IS NULL
        )
    ),
    CONSTRAINT journals_cancelled_shape_check CHECK (
        (state = 'cancelled' AND cancelled_at IS NOT NULL)
        OR (state <> 'cancelled' AND cancelled_at IS NULL)
    ),
    CONSTRAINT journals_version_check CHECK (version > 0),
    CONSTRAINT journals_number_check CHECK (posted_number IS NULL OR posted_number > 0)
);

CREATE UNIQUE INDEX journals_company_number_key
    ON journals (company_id, posted_number)
    WHERE posted_number IS NOT NULL;

CREATE UNIQUE INDEX journals_one_posted_reversal_key
    ON journals (reversal_of_journal_id)
    WHERE state = 'posted' AND reversal_of_journal_id IS NOT NULL;

CREATE INDEX journals_company_list_idx ON journals (company_id, created_at DESC, id DESC);

CREATE TABLE journal_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    journal_id uuid NOT NULL REFERENCES journals (id) ON DELETE CASCADE,
    line_number integer NOT NULL,
    account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    description text NOT NULL DEFAULT '',
    debit numeric NOT NULL DEFAULT 0,
    credit numeric NOT NULL DEFAULT 0,
    CONSTRAINT journal_lines_number_check CHECK (line_number > 0),
    CONSTRAINT journal_lines_description_length CHECK (char_length(description) <= 200),
    CONSTRAINT journal_lines_debit_check CHECK (
        debit >= 0
        AND debit <= 99999999999999999.999
        AND scale(debit) <= 3
        AND debit = debit
    ),
    CONSTRAINT journal_lines_credit_check CHECK (
        credit >= 0
        AND credit <= 99999999999999999.999
        AND scale(credit) <= 3
        AND credit = credit
    ),
    CONSTRAINT journal_lines_one_side_check CHECK (
        (debit = 0 AND credit = 0)
        OR (debit > 0 AND credit = 0)
        OR (debit = 0 AND credit > 0)
    ),
    UNIQUE (journal_id, line_number)
);

CREATE INDEX journal_lines_account_idx ON journal_lines (account_id);

CREATE TABLE journal_number_counters (
    company_id uuid PRIMARY KEY REFERENCES companies (id) ON DELETE CASCADE,
    last_number bigint NOT NULL CHECK (last_number >= 0)
);

CREATE TABLE ledger_idempotency_keys (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    action text NOT NULL,
    idempotency_key text NOT NULL,
    request_fingerprint text NOT NULL,
    journal_id uuid NOT NULL REFERENCES journals (id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, action, idempotency_key),
    CONSTRAINT ledger_idempotency_action_check CHECK (action IN ('post_journal', 'reverse_journal')),
    CONSTRAINT ledger_idempotency_key_length CHECK (char_length(idempotency_key) BETWEEN 8 AND 80)
);

ALTER TABLE security_audit_events
    ADD COLUMN journal_id uuid REFERENCES journals (id) ON DELETE SET NULL,
    ADD COLUMN detail text,
    ADD CONSTRAINT security_audit_events_detail_length CHECK (
        detail IS NULL OR char_length(detail) <= 200
    );

CREATE FUNCTION fiscal_periods_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended(NEW.company_id::text, 42));
    IF EXISTS (
        SELECT 1
        FROM fiscal_periods
        WHERE company_id = NEW.company_id
          AND id IS DISTINCT FROM NEW.id
          AND daterange(starts_on, ends_on, '[]') && daterange(NEW.starts_on, NEW.ends_on, '[]')
    ) THEN
        RAISE EXCEPTION 'period_overlap' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE'
       AND (NEW.starts_on IS DISTINCT FROM OLD.starts_on OR NEW.ends_on IS DISTINCT FROM OLD.ends_on)
       AND EXISTS (
            SELECT 1
            FROM journals
            WHERE company_id = OLD.company_id
              AND state = 'posted'
              AND accounting_date BETWEEN OLD.starts_on AND OLD.ends_on
       ) THEN
        RAISE EXCEPTION 'period_boundaries_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER fiscal_periods_guard
BEFORE INSERT OR UPDATE ON fiscal_periods
FOR EACH ROW
EXECUTE FUNCTION fiscal_periods_guard();

CREATE FUNCTION accounting_settings_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.currency_code IS DISTINCT FROM OLD.currency_code
       OR NEW.decimal_places IS DISTINCT FROM OLD.decimal_places THEN
        RAISE EXCEPTION 'currency_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER accounting_settings_guard
BEFORE UPDATE ON accounting_settings
FOR EACH ROW
EXECUTE FUNCTION accounting_settings_guard();

CREATE FUNCTION accounting_accounts_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF EXISTS (SELECT 1 FROM journal_lines WHERE account_id = OLD.id) THEN
            RAISE EXCEPTION 'account_referenced' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF NEW.company_id IS DISTINCT FROM OLD.company_id OR NEW.code IS DISTINCT FROM OLD.code THEN
        RAISE EXCEPTION 'account_code_immutable' USING ERRCODE = '23514';
    END IF;
    IF NEW.account_type IS DISTINCT FROM OLD.account_type
       OR NEW.reporting_category IS DISTINCT FROM OLD.reporting_category
       OR (OLD.classification_locked AND NOT NEW.classification_locked) THEN
        IF OLD.classification_locked OR EXISTS (
            SELECT 1
            FROM journal_lines
            JOIN journals ON journals.id = journal_lines.journal_id
            WHERE journal_lines.account_id = OLD.id
              AND journals.state = 'posted'
        ) THEN
            RAISE EXCEPTION 'account_classification_locked' USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER accounting_accounts_guard
BEFORE UPDATE OR DELETE ON accounting_accounts
FOR EACH ROW
EXECUTE FUNCTION accounting_accounts_guard();

CREATE FUNCTION journals_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.state = 'posted' AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF TG_OP = 'INSERT' AND NEW.state = 'posted' AND current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF OLD.state = 'posted' OR OLD.state = 'cancelled' THEN
            RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
        END IF;
        IF NEW.state = 'posted' AND current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
        END IF;
        IF NEW.company_id IS DISTINCT FROM OLD.company_id
           OR NEW.created_by IS DISTINCT FROM OLD.created_by
           OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
            RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER journals_guard
BEFORE INSERT OR UPDATE OR DELETE ON journals
FOR EACH ROW
EXECUTE FUNCTION journals_guard();

CREATE FUNCTION journal_lines_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    parent journals%ROWTYPE;
    target_account_id uuid;
    target_journal_id uuid;
BEGIN
    IF TG_OP = 'DELETE' THEN
        target_journal_id := OLD.journal_id;
    ELSE
        target_journal_id := NEW.journal_id;
        target_account_id := NEW.account_id;
    END IF;
    SELECT * INTO parent FROM journals WHERE id = target_journal_id;
    IF parent.state = 'posted' AND current_user <> 'zoom_migrator' THEN
        RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
    END IF;
    IF parent.state = 'cancelled' THEN
        RAISE EXCEPTION 'posted_journal_immutable' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    IF NOT EXISTS (
        SELECT 1
        FROM accounting_accounts
        WHERE id = target_account_id
          AND company_id = parent.company_id
    ) THEN
        RAISE EXCEPTION 'cross_company_account' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM accounting_accounts WHERE id = target_account_id AND NOT active
    ) THEN
        IF parent.reversal_of_journal_id IS NULL OR current_user <> 'zoom_migrator' THEN
            RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (
            SELECT 1
            FROM journal_lines original
            WHERE original.journal_id = parent.reversal_of_journal_id
              AND original.account_id = target_account_id
        ) THEN
            RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER journal_lines_guard
BEFORE INSERT OR UPDATE OR DELETE ON journal_lines
FOR EACH ROW
EXECUTE FUNCTION journal_lines_guard();

CREATE FUNCTION assert_journal_balanced(target uuid) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    journal_state text;
    line_count integer;
    debit_total numeric;
    credit_total numeric;
    bad_lines integer;
BEGIN
    SELECT state INTO journal_state FROM journals WHERE id = target;
    IF journal_state IS DISTINCT FROM 'posted' THEN
        RETURN;
    END IF;
    SELECT COUNT(*),
           COALESCE(SUM(debit), 0),
           COALESCE(SUM(credit), 0),
           COUNT(*) FILTER (
               WHERE NOT ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0))
           )
    INTO line_count, debit_total, credit_total, bad_lines
    FROM journal_lines
    WHERE journal_id = target;
    IF line_count < 2 OR bad_lines > 0 OR debit_total <> credit_total OR debit_total <= 0 THEN
        RAISE EXCEPTION 'unbalanced_journal' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION journal_lines_balanced_trigger() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM assert_journal_balanced(COALESCE(NEW.journal_id, OLD.journal_id));
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER journal_lines_balanced
AFTER INSERT OR UPDATE OR DELETE ON journal_lines
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
EXECUTE FUNCTION journal_lines_balanced_trigger();

CREATE FUNCTION journals_balanced_trigger() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM assert_journal_balanced(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER journals_balanced
AFTER INSERT OR UPDATE OF state ON journals
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
EXECUTE FUNCTION journals_balanced_trigger();

CREATE FUNCTION post_journal(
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
    WHERE journal_id = entry.id;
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
    WHERE id IN (SELECT account_id FROM journal_lines WHERE journal_id = entry.id);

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

CREATE FUNCTION reverse_journal(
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
    WHERE journal_id = original.id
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

REVOKE ALL ON FUNCTION post_journal(uuid, uuid, uuid, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_journal(uuid, uuid, uuid, text, date, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION post_journal(uuid, uuid, uuid, text, bigint) TO zoom_app;
GRANT EXECUTE ON FUNCTION reverse_journal(uuid, uuid, uuid, text, date, text) TO zoom_app;

REVOKE ALL ON TABLE
    accounting_settings,
    fiscal_periods,
    accounting_accounts,
    journals,
    journal_lines,
    journal_number_counters,
    ledger_idempotency_keys
FROM PUBLIC;

GRANT SELECT ON
    accounting_settings,
    fiscal_periods,
    accounting_accounts,
    journals,
    journal_lines
TO zoom_app;

GRANT INSERT ON accounting_settings, fiscal_periods, accounting_accounts, journals, journal_lines TO zoom_app;
GRANT UPDATE ON fiscal_periods, accounting_accounts, journals TO zoom_app;
GRANT DELETE ON journal_lines TO zoom_app;
GRANT UPDATE (last_seen_at, revoked_at) ON sessions TO zoom_app;

REVOKE UPDATE, DELETE ON security_audit_events FROM zoom_app;
GRANT SELECT, INSERT ON security_audit_events TO zoom_app;
