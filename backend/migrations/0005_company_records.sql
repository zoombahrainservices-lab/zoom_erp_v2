-- Company document details, control-account mappings, document numbers,
-- accounting parties, and opening balances posted through the ledger.
-- An opening balance is one posted journal per account. Reversing it releases
-- that account so another opening can be posted. The original journal stays
-- posted. zoom_app cannot edit the posted journal.

ALTER TABLE accounting_settings
    ADD COLUMN legal_name text NOT NULL DEFAULT '',
    ADD COLUMN address text NOT NULL DEFAULT '',
    ADD COLUMN tax_identifier text NOT NULL DEFAULT '',
    ADD COLUMN phone text NOT NULL DEFAULT '',
    ADD COLUMN email text NOT NULL DEFAULT '';

ALTER TABLE accounting_settings
    ADD CONSTRAINT accounting_settings_legal_name_length CHECK (char_length(legal_name) <= 160),
    ADD CONSTRAINT accounting_settings_address_length CHECK (char_length(address) <= 400),
    ADD CONSTRAINT accounting_settings_tax_length CHECK (char_length(tax_identifier) <= 40),
    ADD CONSTRAINT accounting_settings_phone_length CHECK (char_length(phone) <= 40),
    ADD CONSTRAINT accounting_settings_email_length CHECK (char_length(email) <= 120);

ALTER TABLE journals
    ADD COLUMN source_kind text,
    ADD COLUMN source_id uuid;

ALTER TABLE journals
    ADD CONSTRAINT journals_source_check CHECK (
        source_kind IS NULL OR source_kind IN ('opening', 'opening_reversed')
    );

CREATE UNIQUE INDEX journals_one_opening_per_account
    ON journals (company_id, source_id)
    WHERE source_kind = 'opening' AND state = 'posted';

ALTER TABLE ledger_idempotency_keys
    DROP CONSTRAINT ledger_idempotency_action_check;

ALTER TABLE ledger_idempotency_keys
    ADD CONSTRAINT ledger_idempotency_action_check CHECK (
        action IN ('post_journal', 'reverse_journal', 'opening_balance')
    );

CREATE TABLE control_accounts (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    role text NOT NULL,
    account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    PRIMARY KEY (company_id, role),
    UNIQUE (company_id, account_id),
    CONSTRAINT control_accounts_role_check CHECK (
        role IN (
            'accounts_receivable',
            'accounts_payable',
            'opening_balance_equity',
            'sales_revenue',
            'vat_output',
            'vat_input',
            'default_cash',
            'default_bank'
        )
    )
);

CREATE FUNCTION control_accounts_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    found_type text;
    found_company uuid;
    expected text;
BEGIN
    SELECT account_type, company_id
    INTO found_type, found_company
    FROM accounting_accounts
    WHERE id = NEW.account_id;
    IF found_company IS NULL OR found_company IS DISTINCT FROM NEW.company_id THEN
        RAISE EXCEPTION 'cross_company_account' USING ERRCODE = '23514';
    END IF;
    expected := CASE NEW.role
        WHEN 'accounts_receivable' THEN 'asset'
        WHEN 'accounts_payable' THEN 'liability'
        WHEN 'opening_balance_equity' THEN 'equity'
        WHEN 'sales_revenue' THEN 'income'
        WHEN 'vat_output' THEN 'liability'
        WHEN 'vat_input' THEN 'asset'
        WHEN 'default_cash' THEN 'asset'
        WHEN 'default_bank' THEN 'asset'
        ELSE NULL
    END;
    IF expected IS NULL OR found_type IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'control_account_type' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER control_accounts_guard
BEFORE INSERT OR UPDATE ON control_accounts
FOR EACH ROW
EXECUTE FUNCTION control_accounts_guard();

CREATE TABLE document_sequences (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    document_kind text NOT NULL,
    prefix text NOT NULL,
    next_number bigint NOT NULL DEFAULT 1,
    PRIMARY KEY (company_id, document_kind),
    CONSTRAINT document_sequences_kind_check CHECK (
        document_kind IN (
            'invoice',
            'customer_credit',
            'receipt',
            'bill',
            'supplier_credit',
            'payment',
            'expense'
        )
    ),
    CONSTRAINT document_sequences_prefix_check CHECK (
        char_length(btrim(prefix)) BETWEEN 1 AND 12
        AND prefix = btrim(prefix)
    ),
    CONSTRAINT document_sequences_number_check CHECK (next_number >= 1)
);

CREATE TABLE organizations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    name text NOT NULL,
    is_customer boolean NOT NULL DEFAULT false,
    is_supplier boolean NOT NULL DEFAULT false,
    billing_address text NOT NULL DEFAULT '',
    tax_identifier text NOT NULL DEFAULT '',
    phone text NOT NULL DEFAULT '',
    email text NOT NULL DEFAULT '',
    active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT organizations_name_length CHECK (char_length(btrim(name)) BETWEEN 1 AND 160),
    CONSTRAINT organizations_role_check CHECK (is_customer OR is_supplier),
    CONSTRAINT organizations_address_length CHECK (char_length(billing_address) <= 400),
    CONSTRAINT organizations_tax_length CHECK (char_length(tax_identifier) <= 40),
    CONSTRAINT organizations_phone_length CHECK (char_length(phone) <= 40),
    CONSTRAINT organizations_email_length CHECK (char_length(email) <= 120)
);

CREATE INDEX organizations_company_idx ON organizations (company_id, lower(name));

CREATE TABLE organization_contacts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    name text NOT NULL,
    email text NOT NULL DEFAULT '',
    phone text NOT NULL DEFAULT '',
    job_title text NOT NULL DEFAULT '',
    CONSTRAINT organization_contacts_name_length CHECK (char_length(btrim(name)) BETWEEN 1 AND 120),
    CONSTRAINT organization_contacts_email_length CHECK (char_length(email) <= 120),
    CONSTRAINT organization_contacts_phone_length CHECK (char_length(phone) <= 40),
    CONSTRAINT organization_contacts_title_length CHECK (char_length(job_title) <= 80)
);

CREATE FUNCTION release_reversed_opening() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.state = 'posted' AND NEW.reversal_of_journal_id IS NOT NULL THEN
        UPDATE journals
        SET source_kind = 'opening_reversed'
        WHERE id = NEW.reversal_of_journal_id
          AND source_kind = 'opening';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER release_reversed_opening
AFTER INSERT ON journals
FOR EACH ROW
EXECUTE FUNCTION release_reversed_opening();

CREATE FUNCTION post_opening_balance(
    p_company uuid,
    p_actor uuid,
    p_account uuid,
    p_date date,
    p_debit numeric,
    p_credit numeric,
    p_key text
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    fingerprint text;
    existing_id uuid;
    existing_fp text;
    offset_account uuid;
    account_company uuid;
    account_active boolean;
    new_id uuid;
    new_version bigint;
    internal_key text;
BEGIN
    IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,80}$' THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':opening:' || p_key, 42));
    fingerprint := p_account::text || '|' || p_date::text || '|' || p_debit::text || '|' || p_credit::text;

    SELECT keys.journal_id, keys.request_fingerprint
    INTO existing_id, existing_fp
    FROM ledger_idempotency_keys keys
    WHERE keys.company_id = p_company
      AND keys.action = 'opening_balance'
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

    IF p_debit IS NULL OR p_credit IS NULL
       OR p_debit < 0 OR p_credit < 0
       OR p_debit <> p_debit OR p_credit <> p_credit
       OR scale(p_debit) > 3 OR scale(p_credit) > 3
       OR p_debit > 99999999999999999.999
       OR p_credit > 99999999999999999.999 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    IF NOT ((p_debit > 0 AND p_credit = 0) OR (p_credit > 0 AND p_debit = 0)) THEN
        RAISE EXCEPTION 'opening_one_side' USING ERRCODE = '23514';
    END IF;

    SELECT accounting_accounts.company_id, accounting_accounts.active
    INTO account_company, account_active
    FROM accounting_accounts
    WHERE id = p_account
    FOR UPDATE;
    IF account_company IS NULL OR account_company <> p_company THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF NOT account_active THEN
        RAISE EXCEPTION 'inactive_account' USING ERRCODE = '23514';
    END IF;

    SELECT control_accounts.account_id
    INTO offset_account
    FROM control_accounts
    WHERE control_accounts.company_id = p_company
      AND control_accounts.role = 'opening_balance_equity'
    FOR UPDATE;
    IF offset_account IS NULL THEN
        RAISE EXCEPTION 'opening_equity_required' USING ERRCODE = '23514';
    END IF;
    IF offset_account = p_account THEN
        RAISE EXCEPTION 'opening_offset_account' USING ERRCODE = '23514';
    END IF;

    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, source_kind, source_id
    ) VALUES (
        p_company, p_date, 'Opening balance', 'OPENING', 'draft', p_actor, 'opening', p_account
    )
    RETURNING id, version INTO new_id, new_version;

    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (new_id, 1, p_account, 'Opening balance', p_debit, p_credit),
        (new_id, 2, offset_account, 'Opening balance offset', p_credit, p_debit);

    internal_key := 'ob' || replace(new_id::text, '-', '');
    SELECT posted.journal_id, posted.posted_number, posted.journal_state
    INTO journal_id, posted_number, journal_state
    FROM post_journal(p_company, new_id, p_actor, internal_key, new_version) AS posted;

    INSERT INTO ledger_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, journal_id
    ) VALUES (
        p_company, 'opening_balance', p_key, fingerprint, journal_id
    );

    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, journal_id, detail
    ) VALUES (
        'opening_balance_posted', 'success', p_actor, p_company, journal_id, 'opening balance posted'
    );
    RETURN NEXT;
END;
$$;

CREATE FUNCTION allocate_document_number(p_company uuid, p_kind text) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    assigned_prefix text;
    assigned_number bigint;
BEGIN
    SELECT prefix, next_number
    INTO assigned_prefix, assigned_number
    FROM document_sequences
    WHERE company_id = p_company AND document_kind = p_kind
    FOR UPDATE;
    IF assigned_prefix IS NULL THEN
        RAISE EXCEPTION 'sequence_required' USING ERRCODE = '23514';
    END IF;
    UPDATE document_sequences
    SET next_number = next_number + 1
    WHERE company_id = p_company AND document_kind = p_kind;
    RETURN assigned_prefix || '-' || assigned_number::text;
END;
$$;

REVOKE ALL ON FUNCTION post_opening_balance(uuid, uuid, uuid, date, numeric, numeric, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION allocate_document_number(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION post_opening_balance(uuid, uuid, uuid, date, numeric, numeric, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION allocate_document_number(uuid, text) TO zoom_app;

REVOKE ALL ON TABLE control_accounts, document_sequences, organizations, organization_contacts FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON control_accounts, document_sequences, organizations, organization_contacts TO zoom_app;
