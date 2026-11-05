-- Bank registers, transfers, statement import, and reconciliation.
-- A bank register points at an existing ledger account. It does not post an
-- opening balance and it does not store an editable balance.
-- Statement import stores statement rows only. Matching stores links only.
-- Cheque rows are a register. They do not post and they do not settle invoices.
-- The cheque recognition policy is not decided in this migration.

ALTER TABLE control_accounts DROP CONSTRAINT control_accounts_role_check;
ALTER TABLE control_accounts
    ADD CONSTRAINT control_accounts_role_check CHECK (
        role IN (
            'accounts_receivable',
            'accounts_payable',
            'opening_balance_equity',
            'sales_revenue',
            'vat_output',
            'vat_input',
            'default_cash',
            'default_bank',
            'employee_reimbursements',
            'transfer_clearing',
            'bank_charges',
            'bank_interest'
        )
    );

CREATE OR REPLACE FUNCTION control_accounts_guard() RETURNS trigger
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
        WHEN 'employee_reimbursements' THEN 'liability'
        WHEN 'transfer_clearing' THEN 'asset'
        WHEN 'bank_charges' THEN 'expense'
        WHEN 'bank_interest' THEN 'income'
        ELSE NULL
    END;
    IF expected IS NULL OR found_type IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'control_account_type' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION assert_purchase_account(
    p_company uuid,
    p_account uuid,
    p_classification text
) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    found_company uuid;
    found_type text;
    found_category text;
    found_active boolean;
    found_cash boolean;
BEGIN
    SELECT company_id, account_type, reporting_category, active, is_cash_equivalent
    INTO found_company, found_type, found_category, found_active, found_cash
    FROM accounting_accounts
    WHERE id = p_account
    FOR UPDATE;
    IF found_company IS NULL OR found_company <> p_company OR NOT found_active OR found_cash THEN
        RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM control_accounts
        WHERE company_id = p_company
          AND account_id = p_account
          AND role IN (
              'accounts_receivable',
              'accounts_payable',
              'opening_balance_equity',
              'sales_revenue',
              'vat_output',
              'vat_input',
              'default_cash',
              'default_bank',
              'employee_reimbursements',
              'transfer_clearing',
              'bank_interest'
          )
    ) THEN
        RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
    END IF;
    IF p_classification = 'expense'
       AND found_type = 'expense'
       AND found_category IN (
           'cost_of_sales', 'operating_expense', 'other_expense', 'finance_cost', 'income_tax'
       ) THEN
        RETURN;
    END IF;
    IF p_classification = 'inventory' AND found_type = 'asset' AND found_category = 'inventory' THEN
        RETURN;
    END IF;
    IF p_classification = 'asset' AND found_type = 'asset' AND found_category = 'asset' THEN
        RETURN;
    END IF;
    RAISE EXCEPTION 'purchase_account' USING ERRCODE = '23514';
END;
$$;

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
            'bank_interest'
        )
    );

UPDATE reference_document_types
SET implemented = true,
    name = 'Bank or cash transfer',
    allocation_event = 'Official post. Previewing or importing a statement does not allocate a number.'
WHERE legacy_kind = 'future_transfer';

CREATE FUNCTION protect_banking_journal_reversal() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    original_kind text;
BEGIN
    IF NEW.reversal_of_journal_id IS NULL OR NEW.state IS DISTINCT FROM 'posted' THEN
        RETURN NEW;
    END IF;
    SELECT source_kind INTO original_kind FROM journals WHERE id = NEW.reversal_of_journal_id;
    IF original_kind IN ('bank_transfer', 'bank_charge', 'bank_interest')
       AND current_setting('zoom.banking_reversal', true) IS DISTINCT FROM 'allowed' THEN
        RAISE EXCEPTION 'banking_reversal_required' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER protect_banking_journal_reversal
BEFORE INSERT ON journals
FOR EACH ROW EXECUTE FUNCTION protect_banking_journal_reversal();

CREATE TABLE bank_accounts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    display_name text NOT NULL,
    bank_name text NOT NULL,
    account_holder text NOT NULL,
    account_number text NOT NULL,
    iban text,
    currency_code text NOT NULL DEFAULT 'BHD',
    ledger_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    active boolean NOT NULL DEFAULT true,
    notes text,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT bank_accounts_currency_check CHECK (currency_code = 'BHD'),
    CONSTRAINT bank_accounts_name_check CHECK (char_length(btrim(display_name)) BETWEEN 1 AND 80),
    CONSTRAINT bank_accounts_bank_check CHECK (char_length(btrim(bank_name)) BETWEEN 1 AND 80),
    CONSTRAINT bank_accounts_holder_check CHECK (char_length(btrim(account_holder)) BETWEEN 1 AND 120),
    CONSTRAINT bank_accounts_number_check CHECK (char_length(btrim(account_number)) BETWEEN 4 AND 40),
    CONSTRAINT bank_accounts_iban_check CHECK (iban IS NULL OR char_length(btrim(iban)) BETWEEN 15 AND 34),
    CONSTRAINT bank_accounts_notes_check CHECK (notes IS NULL OR char_length(notes) <= 400),
    UNIQUE (company_id, ledger_account_id),
    UNIQUE (company_id, bank_name, account_number)
);

CREATE UNIQUE INDEX bank_accounts_iban_key
    ON bank_accounts (company_id, iban)
    WHERE iban IS NOT NULL;

CREATE FUNCTION bank_accounts_block_delete() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM journal_lines AS line
        JOIN journals ON journals.id = line.journal_id
        WHERE journals.company_id = OLD.company_id
          AND journals.state = 'posted'
          AND line.account_id = OLD.ledger_account_id
    ) OR EXISTS (
        SELECT 1 FROM bank_statement_lines WHERE bank_account_id = OLD.id
    ) OR EXISTS (
        SELECT 1 FROM bank_transfers
        WHERE source_bank_account_id = OLD.id OR destination_bank_account_id = OLD.id
    ) OR EXISTS (
        SELECT 1 FROM cheques WHERE bank_account_id = OLD.id
    ) THEN
        RAISE EXCEPTION 'bank_account_in_use' USING ERRCODE = '23514';
    END IF;
    RETURN OLD;
END;
$$;

CREATE TABLE banking_idempotency_keys (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    action text NOT NULL,
    idempotency_key text NOT NULL,
    request_fingerprint text NOT NULL,
    document_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, action, idempotency_key),
    CONSTRAINT banking_idempotency_key_check CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{8,80}$'),
    CONSTRAINT banking_idempotency_action_check CHECK (
        action IN (
            'save_bank_account',
            'post_transfer',
            'clear_transfer',
            'reverse_transfer',
            'import_statement',
            'post_bank_charge',
            'post_bank_interest',
            'finalize_reconciliation',
            'reopen_reconciliation',
            'save_cheque',
            'save_transfer_draft'
        )
    )
);

CREATE FUNCTION banking_actor(
    p_token_hash bytea,
    p_company uuid,
    p_permission text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_actor uuid;
    v_all boolean;
BEGIN
    v_actor := public.actor_for_company(p_token_hash, p_company, p_permission);
    SELECT all_verticals INTO v_all
    FROM public.company_memberships
    WHERE user_id = v_actor AND company_id = p_company;
    IF NOT COALESCE(v_all, false) THEN
        RAISE EXCEPTION 'company_wide_required' USING ERRCODE = '42501';
    END IF;
    RETURN v_actor;
END;
$$;

CREATE FUNCTION banking_existing_document(
    p_company uuid,
    p_action text,
    p_key text,
    p_fingerprint text
) RETURNS uuid
LANGUAGE plpgsql
AS $$
DECLARE
    v_document uuid;
    v_fingerprint text;
BEGIN
    IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,80}$' OR p_fingerprint IS NULL THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':' || p_action || ':' || p_key, 77));
    SELECT document_id, request_fingerprint
    INTO v_document, v_fingerprint
    FROM banking_idempotency_keys
    WHERE company_id = p_company AND action = p_action AND idempotency_key = p_key;
    IF FOUND THEN
        IF v_fingerprint IS DISTINCT FROM p_fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        RETURN v_document;
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION assert_bank_ledger(p_company uuid, p_account uuid) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    v_company uuid;
    v_type text;
    v_category text;
    v_active boolean;
BEGIN
    SELECT company_id, account_type, reporting_category, active
    INTO v_company, v_type, v_category, v_active
    FROM accounting_accounts
    WHERE id = p_account
    FOR UPDATE;
    IF v_company IS DISTINCT FROM p_company
       OR v_type IS DISTINCT FROM 'asset'
       OR v_category IS DISTINCT FROM 'asset'
       OR NOT COALESCE(v_active, false) THEN
        RAISE EXCEPTION 'bank_ledger' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM control_accounts
        WHERE company_id = p_company
          AND account_id = p_account
          AND role IN ('accounts_receivable', 'vat_input', 'transfer_clearing')
    ) THEN
        RAISE EXCEPTION 'bank_ledger' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION save_bank_account(
    p_company uuid,
    p_actor uuid,
    p_id uuid,
    p_display_name text,
    p_bank_name text,
    p_holder text,
    p_number text,
    p_iban text,
    p_ledger uuid,
    p_notes text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_id uuid;
    v_existing_ledger uuid;
    v_iban text;
BEGIN
    IF p_display_name IS NULL OR char_length(btrim(p_display_name)) NOT BETWEEN 1 AND 80
       OR p_bank_name IS NULL OR char_length(btrim(p_bank_name)) NOT BETWEEN 1 AND 80
       OR p_holder IS NULL OR char_length(btrim(p_holder)) NOT BETWEEN 1 AND 120
       OR p_number IS NULL OR char_length(btrim(p_number)) NOT BETWEEN 4 AND 40
       OR (p_notes IS NOT NULL AND char_length(p_notes) > 400) THEN
        RAISE EXCEPTION 'bank_account_fields' USING ERRCODE = '23514';
    END IF;
    v_iban := NULLIF(btrim(COALESCE(p_iban, '')), '');
    IF v_iban IS NOT NULL AND char_length(v_iban) NOT BETWEEN 15 AND 34 THEN
        RAISE EXCEPTION 'bank_iban' USING ERRCODE = '23514';
    END IF;
    PERFORM assert_bank_ledger(p_company, p_ledger);
    IF p_id IS NULL THEN
        IF EXISTS (
            SELECT 1 FROM bank_accounts
            WHERE company_id = p_company AND ledger_account_id = p_ledger
        ) THEN
            RAISE EXCEPTION 'duplicate_bank_mapping' USING ERRCODE = '23514';
        END IF;
        INSERT INTO bank_accounts (
            company_id, display_name, bank_name, account_holder, account_number,
            iban, currency_code, ledger_account_id, notes, created_by
        ) VALUES (
            p_company, btrim(p_display_name), btrim(p_bank_name), btrim(p_holder), btrim(p_number),
            v_iban, 'BHD', p_ledger, NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor
        ) RETURNING id INTO v_id;
    ELSE
        SELECT ledger_account_id INTO v_existing_ledger
        FROM bank_accounts
        WHERE id = p_id AND company_id = p_company
        FOR UPDATE;
        IF v_existing_ledger IS NULL THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        IF v_existing_ledger IS DISTINCT FROM p_ledger AND (
            EXISTS (SELECT 1 FROM bank_statement_lines WHERE bank_account_id = p_id)
            OR EXISTS (
                SELECT 1 FROM bank_transfers
                WHERE source_bank_account_id = p_id OR destination_bank_account_id = p_id
            )
        ) THEN
            RAISE EXCEPTION 'bank_ledger_locked' USING ERRCODE = '23514';
        END IF;
        IF EXISTS (
            SELECT 1 FROM bank_accounts
            WHERE company_id = p_company AND ledger_account_id = p_ledger AND id <> p_id
        ) THEN
            RAISE EXCEPTION 'duplicate_bank_mapping' USING ERRCODE = '23514';
        END IF;
        UPDATE bank_accounts
        SET display_name = btrim(p_display_name),
            bank_name = btrim(p_bank_name),
            account_holder = btrim(p_holder),
            account_number = btrim(p_number),
            iban = v_iban,
            ledger_account_id = p_ledger,
            notes = NULLIF(btrim(COALESCE(p_notes, '')), ''),
            updated_at = now()
        WHERE id = p_id;
        v_id := p_id;
    END IF;
    UPDATE accounting_accounts
    SET is_cash_equivalent = true, updated_at = now()
    WHERE id = p_ledger AND company_id = p_company AND NOT is_cash_equivalent;
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_account_saved', 'success', p_actor, p_company, 'bank account saved');
    RETURN v_id;
END;
$$;

CREATE FUNCTION deactivate_bank_account(p_company uuid, p_actor uuid, p_id uuid) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE bank_accounts
    SET active = false, updated_at = now()
    WHERE id = p_id AND company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_account_deactivated', 'success', p_actor, p_company, 'bank account deactivated');
END;
$$;

CREATE TABLE bank_transfers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    mode text NOT NULL,
    state text NOT NULL,
    source_bank_account_id uuid REFERENCES bank_accounts (id),
    destination_bank_account_id uuid REFERENCES bank_accounts (id),
    source_ledger_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    destination_ledger_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    amount numeric(20, 3) NOT NULL,
    accounting_date date NOT NULL,
    clearance_date date,
    reference text,
    notes text,
    business_reference text,
    journal_id uuid REFERENCES journals (id),
    clearance_journal_id uuid REFERENCES journals (id),
    group_numbering boolean NOT NULL DEFAULT true,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT bank_transfers_mode_check CHECK (mode IN ('same_day', 'in_transit')),
    CONSTRAINT bank_transfers_state_check CHECK (
        state IN ('draft', 'posted', 'in_transit', 'cleared', 'reversed')
    ),
    CONSTRAINT bank_transfers_amount_check CHECK (amount > 0 AND scale(amount) <= 3),
    CONSTRAINT bank_transfers_accounts_check CHECK (source_ledger_account_id <> destination_ledger_account_id),
    CONSTRAINT bank_transfers_reference_check CHECK (reference IS NULL OR char_length(reference) <= 80),
    CONSTRAINT bank_transfers_notes_check CHECK (notes IS NULL OR char_length(notes) <= 400)
);

CREATE FUNCTION assert_transfer_ledger(p_company uuid, p_bank uuid, p_ledger uuid) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    v_company uuid;
    v_ledger uuid;
    v_active boolean;
    v_account_company uuid;
    v_type text;
    v_account_active boolean;
BEGIN
    IF p_bank IS NOT NULL THEN
        SELECT company_id, ledger_account_id, active
        INTO v_company, v_ledger, v_active
        FROM bank_accounts
        WHERE id = p_bank
        FOR UPDATE;
        IF v_company IS DISTINCT FROM p_company OR v_ledger IS DISTINCT FROM p_ledger OR NOT COALESCE(v_active, false) THEN
            RAISE EXCEPTION 'bank_account_inactive' USING ERRCODE = '23514';
        END IF;
    ELSE
        IF EXISTS (
            SELECT 1 FROM control_accounts
            WHERE company_id = p_company
              AND account_id = p_ledger
              AND role IN ('default_cash', 'default_bank')
        ) THEN
            NULL;
        ELSIF EXISTS (
            SELECT 1 FROM bank_accounts
            WHERE company_id = p_company AND ledger_account_id = p_ledger
        ) THEN
            RAISE EXCEPTION 'bank_ledger' USING ERRCODE = '23514';
        ELSE
            PERFORM assert_bank_ledger(p_company, p_ledger);
        END IF;
    END IF;
    SELECT company_id, account_type, active
    INTO v_account_company, v_type, v_account_active
    FROM accounting_accounts
    WHERE id = p_ledger
    FOR UPDATE;
    IF v_account_company IS DISTINCT FROM p_company OR v_type IS DISTINCT FROM 'asset' OR NOT v_account_active THEN
        RAISE EXCEPTION 'bank_account_inactive' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION post_linked_journal(
    p_company uuid,
    p_actor uuid,
    p_date date,
    p_description text,
    p_reference text,
    p_source_kind text,
    p_source uuid,
    p_debit_account uuid,
    p_credit_account uuid,
    p_debit_label text,
    p_credit_label text,
    p_amount numeric
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_journal uuid;
    v_version bigint;
    v_key text;
BEGIN
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by,
        source_kind, source_id, group_numbering, vertical_id
    ) VALUES (
        p_company, p_date, left(p_description, 200), left(COALESCE(p_reference, ''), 40),
        'draft', p_actor, p_source_kind, p_source, true, NULL
    ) RETURNING id, version INTO v_journal, v_version;
    INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
    VALUES
        (v_journal, 1, p_debit_account, left(p_debit_label, 200), p_amount, 0),
        (v_journal, 2, p_credit_account, left(p_credit_label, 200), 0, p_amount);
    v_key := 'bk' || replace(v_journal::text, '-', '');
    PERFORM post_journal(p_company, v_journal, p_actor, v_key, v_version);
    RETURN v_journal;
END;
$$;

CREATE FUNCTION post_bank_transfer(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_mode text,
    p_source_bank uuid,
    p_destination_bank uuid,
    p_source_ledger uuid,
    p_destination_ledger uuid,
    p_amount numeric,
    p_date date,
    p_reference text,
    p_notes text,
    p_existing uuid DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_id uuid;
    v_clearing uuid;
    v_journal uuid;
    v_number text;
    v_state text;
BEGIN
    v_existing := banking_existing_document(p_company, 'post_transfer', p_key, p_fingerprint);
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    IF p_mode NOT IN ('same_day', 'in_transit') THEN
        RAISE EXCEPTION 'transfer_mode' USING ERRCODE = '23514';
    END IF;
    IF p_source_ledger = p_destination_ledger
       OR (p_source_bank IS NOT NULL AND p_source_bank = p_destination_bank) THEN
        RAISE EXCEPTION 'same_account' USING ERRCODE = '23514';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL THEN
        RAISE EXCEPTION 'accounting_date_required' USING ERRCODE = '23514';
    END IF;
    IF p_reference IS NOT NULL AND char_length(p_reference) > 80 THEN
        RAISE EXCEPTION 'bank_account_fields' USING ERRCODE = '23514';
    END IF;
    PERFORM assert_transfer_ledger(p_company, p_source_bank, p_source_ledger);
    PERFORM assert_transfer_ledger(p_company, p_destination_bank, p_destination_ledger);
    IF p_existing IS NULL THEN
        v_id := gen_random_uuid();
    ELSE
        SELECT id INTO v_id
        FROM bank_transfers
        WHERE id = p_existing AND company_id = p_company AND state = 'draft'
        FOR UPDATE;
        IF v_id IS NULL THEN
            RAISE EXCEPTION 'transfer_state' USING ERRCODE = '23514';
        END IF;
    END IF;
    IF p_mode = 'in_transit' THEN
        SELECT account_id INTO v_clearing
        FROM control_accounts
        WHERE company_id = p_company AND role = 'transfer_clearing'
        FOR UPDATE;
        IF v_clearing IS NULL OR v_clearing IN (p_source_ledger, p_destination_ledger) THEN
            RAISE EXCEPTION 'transfer_clearing_required' USING ERRCODE = '23514';
        END IF;
        v_state := 'in_transit';
    ELSE
        v_state := 'posted';
    END IF;
    PERFORM reference_context(NULL, p_date, true, v_id);
    v_number := allocate_document_number(p_company, 'future_transfer');
    IF p_mode = 'same_day' THEN
        v_journal := post_linked_journal(
            p_company, p_actor, p_date,
            'Transfer ' || v_number, v_number, 'bank_transfer', v_id,
            p_destination_ledger, p_source_ledger,
            'Transfer in', 'Transfer out', p_amount
        );
    ELSE
        v_journal := post_linked_journal(
            p_company, p_actor, p_date,
            'Transfer in transit ' || v_number, v_number, 'bank_transfer', v_id,
            v_clearing, p_source_ledger,
            'Transfer clearing', 'Transfer out', p_amount
        );
    END IF;
    IF p_existing IS NULL THEN
        INSERT INTO bank_transfers (
            id, company_id, mode, state, source_bank_account_id, destination_bank_account_id,
            source_ledger_account_id, destination_ledger_account_id, amount, accounting_date,
            reference, notes, business_reference, journal_id, group_numbering, created_by
        ) VALUES (
            v_id, p_company, p_mode, v_state, p_source_bank, p_destination_bank,
            p_source_ledger, p_destination_ledger, p_amount, p_date,
            NULLIF(btrim(COALESCE(p_reference, '')), ''), NULLIF(btrim(COALESCE(p_notes, '')), ''),
            v_number, v_journal, true, p_actor
        );
    ELSE
        UPDATE bank_transfers
        SET mode = p_mode, state = v_state,
            source_bank_account_id = p_source_bank,
            destination_bank_account_id = p_destination_bank,
            source_ledger_account_id = p_source_ledger,
            destination_ledger_account_id = p_destination_ledger,
            amount = p_amount, accounting_date = p_date,
            reference = NULLIF(btrim(COALESCE(p_reference, '')), ''),
            notes = NULLIF(btrim(COALESCE(p_notes, '')), ''),
            business_reference = v_number, journal_id = v_journal, updated_at = now()
        WHERE id = v_id;
    END IF;
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, 'post_transfer', p_key, p_fingerprint, v_id);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, journal_id, detail)
    VALUES ('bank_transfer_posted', 'success', p_actor, p_company, v_journal, 'bank transfer posted');
    RETURN v_id;
END;
$$;

CREATE FUNCTION clear_bank_transfer(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_transfer uuid,
    p_date date
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_row bank_transfers%ROWTYPE;
    v_clearing uuid;
    v_journal uuid;
BEGIN
    v_existing := banking_existing_document(p_company, 'clear_transfer', p_key, p_fingerprint);
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    SELECT * INTO v_row FROM bank_transfers WHERE id = p_transfer AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_row.state IS DISTINCT FROM 'in_transit' OR v_row.mode IS DISTINCT FROM 'in_transit' THEN
        RAISE EXCEPTION 'transfer_state' USING ERRCODE = '23514';
    END IF;
    IF p_date IS NULL OR p_date <= v_row.accounting_date THEN
        RAISE EXCEPTION 'clearance_date' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO v_clearing FROM control_accounts
    WHERE company_id = p_company AND role = 'transfer_clearing';
    IF v_clearing IS NULL THEN
        RAISE EXCEPTION 'transfer_clearing_required' USING ERRCODE = '23514';
    END IF;
    PERFORM assert_transfer_ledger(p_company, v_row.destination_bank_account_id, v_row.destination_ledger_account_id);
    v_journal := post_linked_journal(
        p_company, p_actor, p_date,
        'Transfer clearance ' || COALESCE(v_row.business_reference, ''),
        COALESCE(v_row.business_reference, ''),
        'bank_transfer', v_row.id,
        v_row.destination_ledger_account_id, v_clearing,
        'Transfer in', 'Transfer clearing', v_row.amount
    );
    UPDATE bank_transfers
    SET state = 'cleared', clearance_date = p_date, clearance_journal_id = v_journal, updated_at = now()
    WHERE id = v_row.id;
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, 'clear_transfer', p_key, p_fingerprint, v_row.id);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, journal_id, detail)
    VALUES ('bank_transfer_cleared', 'success', p_actor, p_company, v_journal, 'transfer cleared');
    RETURN v_row.id;
END;
$$;

CREATE FUNCTION reverse_bank_transfer(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_transfer uuid,
    p_date date,
    p_reason text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_row bank_transfers%ROWTYPE;
    v_key text;
BEGIN
    v_existing := banking_existing_document(p_company, 'reverse_transfer', p_key, p_fingerprint);
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) NOT BETWEEN 1 AND 200 OR p_date IS NULL THEN
        RAISE EXCEPTION 'reversal_reason_required' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO v_row FROM bank_transfers WHERE id = p_transfer AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_row.state = 'draft' THEN
        UPDATE bank_transfers SET state = 'reversed', updated_at = now() WHERE id = v_row.id;
        INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
        VALUES (p_company, 'reverse_transfer', p_key, p_fingerprint, v_row.id);
        INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
        VALUES ('bank_transfer_reversed', 'success', p_actor, p_company, 'draft bank transfer discarded');
        RETURN v_row.id;
    END IF;
    IF v_row.state NOT IN ('posted', 'in_transit', 'cleared') OR v_row.journal_id IS NULL THEN
        RAISE EXCEPTION 'transfer_state' USING ERRCODE = '23514';
    END IF;
    PERFORM set_config('zoom.banking_reversal', 'allowed', true);
    IF v_row.clearance_journal_id IS NOT NULL THEN
        v_key := 'rc' || replace(v_row.clearance_journal_id::text, '-', '');
        PERFORM reverse_journal(p_company, v_row.clearance_journal_id, p_actor, v_key, p_date, btrim(p_reason));
    END IF;
    v_key := 'rs' || replace(v_row.journal_id::text, '-', '');
    PERFORM reverse_journal(p_company, v_row.journal_id, p_actor, v_key, p_date, btrim(p_reason));
    UPDATE bank_transfers SET state = 'reversed', updated_at = now() WHERE id = v_row.id;
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, 'reverse_transfer', p_key, p_fingerprint, v_row.id);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, journal_id, detail)
    VALUES ('bank_transfer_reversed', 'success', p_actor, p_company, v_row.journal_id, 'bank transfer reversed');
    RETURN v_row.id;
END;
$$;

CREATE FUNCTION save_bank_transfer_draft(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_mode text,
    p_source_bank uuid,
    p_destination_bank uuid,
    p_source_ledger uuid,
    p_destination_ledger uuid,
    p_amount numeric,
    p_date date,
    p_reference text,
    p_notes text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_id uuid;
BEGIN
    v_existing := banking_existing_document(p_company, 'save_transfer_draft', p_key, p_fingerprint);
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    IF p_mode NOT IN ('same_day', 'in_transit') THEN
        RAISE EXCEPTION 'transfer_mode' USING ERRCODE = '23514';
    END IF;
    IF p_source_ledger = p_destination_ledger
       OR (p_source_bank IS NOT NULL AND p_source_bank = p_destination_bank) THEN
        RAISE EXCEPTION 'same_account' USING ERRCODE = '23514';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 OR p_date IS NULL THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    PERFORM assert_transfer_ledger(p_company, p_source_bank, p_source_ledger);
    PERFORM assert_transfer_ledger(p_company, p_destination_bank, p_destination_ledger);
    INSERT INTO bank_transfers (
        company_id, mode, state, source_bank_account_id, destination_bank_account_id,
        source_ledger_account_id, destination_ledger_account_id, amount, accounting_date,
        reference, notes, group_numbering, created_by
    ) VALUES (
        p_company, p_mode, 'draft', p_source_bank, p_destination_bank,
        p_source_ledger, p_destination_ledger, p_amount, p_date,
        NULLIF(btrim(COALESCE(p_reference, '')), ''), NULLIF(btrim(COALESCE(p_notes, '')), ''),
        true, p_actor
    ) RETURNING id INTO v_id;
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, 'save_transfer_draft', p_key, p_fingerprint, v_id);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_transfer_drafted', 'success', p_actor, p_company, 'bank transfer saved as draft');
    RETURN v_id;
END;
$$;

CREATE TABLE bank_adjustments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    bank_account_id uuid NOT NULL REFERENCES bank_accounts (id),
    kind text NOT NULL,
    amount numeric(20, 3) NOT NULL,
    accounting_date date NOT NULL,
    offset_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    journal_id uuid REFERENCES journals (id),
    state text NOT NULL,
    notes text,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT bank_adjustments_kind_check CHECK (kind IN ('charge', 'interest')),
    CONSTRAINT bank_adjustments_state_check CHECK (state IN ('posted', 'reversed')),
    CONSTRAINT bank_adjustments_amount_check CHECK (amount > 0 AND scale(amount) <= 3)
);

CREATE FUNCTION post_bank_adjustment(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_action text,
    p_kind text,
    p_bank uuid,
    p_amount numeric,
    p_date date,
    p_notes text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_bank bank_accounts%ROWTYPE;
    v_offset uuid;
    v_id uuid;
    v_journal uuid;
BEGIN
    v_existing := banking_existing_document(p_company, p_action, p_key, p_fingerprint);
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    IF p_kind NOT IN ('charge', 'interest') OR p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 OR p_date IS NULL THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO v_bank FROM bank_accounts WHERE id = p_bank AND company_id = p_company FOR UPDATE;
    IF NOT FOUND OR NOT v_bank.active THEN
        RAISE EXCEPTION 'bank_account_inactive' USING ERRCODE = '23514';
    END IF;
    SELECT account_id INTO v_offset FROM control_accounts
    WHERE company_id = p_company AND role = CASE WHEN p_kind = 'charge' THEN 'bank_charges' ELSE 'bank_interest' END;
    IF v_offset IS NULL OR v_offset = v_bank.ledger_account_id THEN
        RAISE EXCEPTION 'bank_offset_required' USING ERRCODE = '23514';
    END IF;
    v_id := gen_random_uuid();
    IF p_kind = 'charge' THEN
        v_journal := post_linked_journal(
            p_company, p_actor, p_date, 'Bank charge', COALESCE(p_notes, 'Bank charge'),
            'bank_charge', v_id, v_offset, v_bank.ledger_account_id, 'Bank charge', 'Bank account', p_amount
        );
    ELSE
        v_journal := post_linked_journal(
            p_company, p_actor, p_date, 'Bank interest', COALESCE(p_notes, 'Bank interest'),
            'bank_interest', v_id, v_bank.ledger_account_id, v_offset, 'Bank account', 'Bank interest', p_amount
        );
    END IF;
    INSERT INTO bank_adjustments (
        id, company_id, bank_account_id, kind, amount, accounting_date, offset_account_id,
        journal_id, state, notes, created_by
    ) VALUES (
        v_id, p_company, p_bank, p_kind, p_amount, p_date, v_offset, v_journal, 'posted',
        NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor
    );
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, p_action, p_key, p_fingerprint, v_id);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, journal_id, detail)
    VALUES ('bank_adjustment_posted', 'success', p_actor, p_company, v_journal, 'bank adjustment posted');
    RETURN v_id;
END;
$$;

CREATE TABLE bank_statement_imports (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    bank_account_id uuid NOT NULL REFERENCES bank_accounts (id),
    file_name text NOT NULL,
    file_sha256 text NOT NULL,
    source_metadata jsonb NOT NULL,
    accepted_count integer NOT NULL,
    rejected_count integer NOT NULL,
    suspected_count integer NOT NULL,
    imported_by uuid REFERENCES users (id) ON DELETE SET NULL,
    imported_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT bank_statement_imports_hash_check CHECK (file_sha256 ~ '^[0-9a-f]{64}$'),
    CONSTRAINT bank_statement_imports_name_check CHECK (char_length(file_name) BETWEEN 1 AND 200)
);

CREATE UNIQUE INDEX bank_statement_imports_file_key
    ON bank_statement_imports (bank_account_id, file_sha256);

CREATE TABLE bank_statement_lines (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    import_id uuid NOT NULL REFERENCES bank_statement_imports (id) ON DELETE CASCADE,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    bank_account_id uuid NOT NULL REFERENCES bank_accounts (id),
    row_number integer NOT NULL,
    booking_date date,
    value_date date,
    description text,
    bank_reference text,
    signed_amount numeric(20, 3),
    running_balance numeric(20, 3),
    raw_booking_date text,
    raw_value_date text,
    raw_description text,
    raw_reference text,
    raw_amount text,
    raw_debit text,
    raw_credit text,
    raw_balance text,
    status text NOT NULL,
    duplicate_status text NOT NULL,
    reject_reason text,
    review_note text,
    reviewed_by uuid REFERENCES users (id) ON DELETE SET NULL,
    reviewed_at timestamptz,
    CONSTRAINT bank_statement_lines_status_check CHECK (status IN ('accepted', 'rejected')),
    CONSTRAINT bank_statement_lines_duplicate_check CHECK (
        duplicate_status IN ('clear', 'suspected', 'accepted_by_review', 'rejected_by_review')
    ),
    CONSTRAINT bank_statement_lines_amount_check CHECK (
        signed_amount IS NULL OR scale(signed_amount) <= 3
    ),
    CONSTRAINT bank_statement_lines_accepted_check CHECK (
        status <> 'accepted'
        OR (booking_date IS NOT NULL AND signed_amount IS NOT NULL AND signed_amount <> 0)
    )
);

CREATE UNIQUE INDEX bank_statement_reference_key
    ON bank_statement_lines (bank_account_id, bank_reference)
    WHERE status = 'accepted' AND bank_reference IS NOT NULL AND bank_reference <> '';

CREATE FUNCTION import_bank_statement(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_bank uuid,
    p_file_name text,
    p_file_sha256 text,
    p_metadata jsonb,
    p_rows jsonb
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_bank_company uuid;
    v_import uuid;
    element jsonb;
    v_row integer;
    v_date date;
    v_value date;
    v_description text;
    v_reference text;
    v_amount numeric;
    v_balance numeric;
    v_reason text;
    v_status text;
    v_duplicate text;
    v_accepted integer := 0;
    v_rejected integer := 0;
    v_suspected integer := 0;
BEGIN
    v_existing := banking_existing_document(p_company, 'import_statement', p_key, p_fingerprint);
    PERFORM pg_advisory_xact_lock(hashtextextended(p_bank::text, 78));
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    SELECT company_id INTO v_bank_company FROM bank_accounts WHERE id = p_bank FOR UPDATE;
    IF v_bank_company IS DISTINCT FROM p_company THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF p_file_sha256 IS NULL OR p_file_sha256 !~ '^[0-9a-f]{64}$' OR p_file_name IS NULL THEN
        RAISE EXCEPTION 'statement_file' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM bank_statement_imports
        WHERE bank_account_id = p_bank AND file_sha256 = p_file_sha256
    ) THEN
        RAISE EXCEPTION 'duplicate_file' USING ERRCODE = '23514';
    END IF;
    v_import := gen_random_uuid();
    INSERT INTO bank_statement_imports (
        id, company_id, bank_account_id, file_name, file_sha256, source_metadata,
        accepted_count, rejected_count, suspected_count, imported_by
    ) VALUES (
        v_import, p_company, p_bank, left(p_file_name, 200), p_file_sha256, COALESCE(p_metadata, '{}'::jsonb),
        0, 0, 0, p_actor
    );
    FOR element IN SELECT value FROM jsonb_array_elements(COALESCE(p_rows, '[]'::jsonb))
    LOOP
        v_row := COALESCE((element->>'row_number')::integer, 0);
        v_reason := NULLIF(element->>'reject_reason', '');
        v_description := COALESCE(element->>'description', '');
        v_reference := NULLIF(btrim(COALESCE(element->>'bank_reference', '')), '');
        v_date := NULL;
        v_value := NULL;
        v_amount := NULL;
        v_balance := NULL;
        v_status := 'accepted';
        v_duplicate := 'clear';
        IF v_reason IS NOT NULL THEN
            v_status := 'rejected';
        ELSE
            BEGIN
                v_date := (element->>'booking_date')::date;
                IF NULLIF(element->>'value_date', '') IS NOT NULL THEN
                    v_value := (element->>'value_date')::date;
                END IF;
                v_amount := (element->>'signed_amount')::numeric;
                IF NULLIF(element->>'running_balance', '') IS NOT NULL THEN
                    v_balance := (element->>'running_balance')::numeric;
                END IF;
            EXCEPTION
                WHEN others THEN
                    v_status := 'rejected';
                    v_reason := 'amount_or_date_invalid';
            END;
            IF v_status = 'accepted' AND (v_date IS NULL OR v_amount IS NULL OR v_amount = 0 OR scale(v_amount) > 3) THEN
                v_status := 'rejected';
                v_reason := 'amount_or_date_invalid';
            END IF;
            IF v_status = 'accepted' AND char_length(btrim(v_description)) = 0 AND v_reference IS NULL THEN
                v_status := 'rejected';
                v_reason := 'description_required';
            END IF;
            IF v_status = 'accepted' AND v_reference IS NOT NULL AND EXISTS (
                SELECT 1 FROM bank_statement_lines
                WHERE bank_account_id = p_bank AND bank_reference = v_reference AND status = 'accepted'
            ) THEN
                v_status := 'rejected';
                v_reason := 'duplicate_identifier';
            END IF;
            IF v_status = 'accepted' AND EXISTS (
                SELECT 1 FROM bank_statement_lines
                WHERE bank_account_id = p_bank
                  AND status = 'accepted'
                  AND booking_date = v_date
                  AND signed_amount = v_amount
                  AND lower(btrim(description)) = lower(btrim(v_description))
            ) THEN
                v_duplicate := 'suspected';
                UPDATE bank_statement_lines
                SET duplicate_status = 'suspected'
                WHERE bank_account_id = p_bank
                  AND status = 'accepted'
                  AND booking_date = v_date
                  AND signed_amount = v_amount
                  AND lower(btrim(description)) = lower(btrim(v_description))
                  AND duplicate_status = 'clear';
            END IF;
        END IF;
        INSERT INTO bank_statement_lines (
            import_id, company_id, bank_account_id, row_number, booking_date, value_date,
            description, bank_reference, signed_amount, running_balance,
            raw_booking_date, raw_value_date, raw_description, raw_reference,
            raw_amount, raw_debit, raw_credit, raw_balance, status, duplicate_status, reject_reason
        ) VALUES (
            v_import, p_company, p_bank, v_row,
            CASE WHEN v_status = 'accepted' THEN v_date ELSE NULL END,
            v_value, left(v_description, 400), v_reference,
            CASE WHEN v_status = 'accepted' THEN v_amount ELSE NULL END,
            v_balance,
            left(COALESCE(element->>'raw_booking_date', ''), 80),
            left(COALESCE(element->>'raw_value_date', ''), 80),
            left(COALESCE(element->>'raw_description', ''), 400),
            left(COALESCE(element->>'raw_reference', ''), 80),
            left(COALESCE(element->>'raw_amount', ''), 80),
            left(COALESCE(element->>'raw_debit', ''), 80),
            left(COALESCE(element->>'raw_credit', ''), 80),
            left(COALESCE(element->>'raw_balance', ''), 80),
            v_status, v_duplicate, v_reason
        );
        IF v_status = 'accepted' THEN
            v_accepted := v_accepted + 1;
            IF v_duplicate = 'suspected' THEN
                v_suspected := v_suspected + 1;
            END IF;
        ELSE
            v_rejected := v_rejected + 1;
        END IF;
    END LOOP;
    SELECT COUNT(*) FILTER (WHERE status = 'accepted'),
           COUNT(*) FILTER (WHERE status = 'rejected'),
           COUNT(*) FILTER (WHERE duplicate_status = 'suspected')
    INTO v_accepted, v_rejected, v_suspected
    FROM bank_statement_lines
    WHERE import_id = v_import;
    UPDATE bank_statement_imports
    SET accepted_count = v_accepted, rejected_count = v_rejected, suspected_count = v_suspected
    WHERE id = v_import;
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, 'import_statement', p_key, p_fingerprint, v_import);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_statement_imported', 'success', p_actor, p_company, 'statement imported');
    RETURN v_import;
END;
$$;

CREATE FUNCTION review_statement_line(
    p_company uuid,
    p_actor uuid,
    p_line uuid,
    p_decision text,
    p_note text
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF p_decision NOT IN ('accept', 'reject')
       OR p_note IS NULL OR char_length(btrim(p_note)) NOT BETWEEN 8 AND 200 THEN
        RAISE EXCEPTION 'duplicate_review' USING ERRCODE = '23514';
    END IF;
    UPDATE bank_statement_lines
    SET duplicate_status = CASE WHEN p_decision = 'accept' THEN 'accepted_by_review' ELSE 'rejected_by_review' END,
        review_note = btrim(p_note),
        reviewed_by = p_actor,
        reviewed_at = now()
    WHERE id = p_line
      AND company_id = p_company
      AND duplicate_status = 'suspected'
      AND status = 'accepted';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'duplicate_review' USING ERRCODE = '23514';
    END IF;
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_duplicate_reviewed', 'success', p_actor, p_company, left(btrim(p_note), 200));
END;
$$;

CREATE TABLE bank_reconciliations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    bank_account_id uuid NOT NULL REFERENCES bank_accounts (id),
    period_start date NOT NULL,
    period_end date NOT NULL,
    opening_balance numeric(20, 3) NOT NULL,
    closing_balance numeric(20, 3) NOT NULL,
    status text NOT NULL,
    difference numeric(20, 3),
    snapshot jsonb,
    prepared_by uuid REFERENCES users (id) ON DELETE SET NULL,
    prepared_at timestamptz NOT NULL DEFAULT now(),
    finalized_by uuid REFERENCES users (id) ON DELETE SET NULL,
    finalized_at timestamptz,
    reopened_by uuid REFERENCES users (id) ON DELETE SET NULL,
    reopened_at timestamptz,
    reopen_reason text,
    CONSTRAINT bank_reconciliations_status_check CHECK (status IN ('draft', 'finalized', 'reopened')),
    CONSTRAINT bank_reconciliations_period_check CHECK (period_start <= period_end),
    CONSTRAINT bank_reconciliations_scale_check CHECK (
        scale(opening_balance) <= 3 AND scale(closing_balance) <= 3
    )
);

CREATE TABLE bank_reconciliation_history (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    reconciliation_id uuid NOT NULL REFERENCES bank_reconciliations (id) ON DELETE CASCADE,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    snapshot jsonb NOT NULL,
    status text NOT NULL,
    recorded_by uuid REFERENCES users (id) ON DELETE SET NULL,
    recorded_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE bank_matches (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    reconciliation_id uuid NOT NULL REFERENCES bank_reconciliations (id) ON DELETE CASCADE,
    statement_line_id uuid NOT NULL REFERENCES bank_statement_lines (id),
    journal_line_id uuid NOT NULL REFERENCES journal_lines (id),
    amount numeric(20, 3) NOT NULL,
    book_sign smallint NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (reconciliation_id, statement_line_id, journal_line_id),
    CONSTRAINT bank_matches_amount_check CHECK (amount > 0 AND scale(amount) <= 3),
    CONSTRAINT bank_matches_sign_check CHECK (book_sign IN (-1, 1))
);

CREATE FUNCTION save_bank_reconciliation(
    p_company uuid,
    p_actor uuid,
    p_id uuid,
    p_bank uuid,
    p_start date,
    p_end date,
    p_opening numeric,
    p_closing numeric
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_id uuid;
    v_status text;
BEGIN
    IF p_start IS NULL OR p_end IS NULL OR p_start > p_end
       OR p_opening IS NULL OR p_closing IS NULL
       OR scale(p_opening) > 3 OR scale(p_closing) > 3 THEN
        RAISE EXCEPTION 'reconciliation_period' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM bank_accounts WHERE id = p_bank AND company_id = p_company) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF p_id IS NULL THEN
        INSERT INTO bank_reconciliations (
            company_id, bank_account_id, period_start, period_end, opening_balance, closing_balance,
            status, prepared_by
        ) VALUES (
            p_company, p_bank, p_start, p_end, p_opening, p_closing, 'draft', p_actor
        ) RETURNING id INTO v_id;
        RETURN v_id;
    END IF;
    SELECT status INTO v_status FROM bank_reconciliations WHERE id = p_id AND company_id = p_company FOR UPDATE;
    IF v_status IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_status = 'finalized' THEN
        RAISE EXCEPTION 'reconciliation_finalized' USING ERRCODE = '23514';
    END IF;
    UPDATE bank_reconciliations
    SET bank_account_id = p_bank, period_start = p_start, period_end = p_end,
        opening_balance = p_opening, closing_balance = p_closing
    WHERE id = p_id;
    RETURN p_id;
END;
$$;

CREATE FUNCTION bank_line_open_amount(p_line uuid) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT CASE WHEN line.debit > 0 THEN line.debit ELSE line.credit END
           - COALESCE((SELECT SUM(amount) FROM bank_matches WHERE journal_line_id = line.id), 0)
    FROM journal_lines AS line
    WHERE line.id = p_line;
$$;

CREATE FUNCTION bank_reconciliation_figures(p_session uuid)
RETURNS TABLE (
    book_balance numeric,
    outstanding_deposits numeric,
    outstanding_payments numeric,
    difference numeric,
    unaccounted_lines integer,
    unresolved_duplicates integer,
    arithmetic_ok boolean
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_session bank_reconciliations%ROWTYPE;
    v_ledger uuid;
    v_previous_end date;
    v_snapshot jsonb;
    v_deposits numeric := 0;
    v_payments numeric := 0;
    v_book numeric := 0;
    v_movement numeric := 0;
    v_line record;
    v_seen uuid[] := ARRAY[]::uuid[];
    v_remaining numeric;
    v_side text;
    carried jsonb;
BEGIN
    SELECT * INTO v_session FROM bank_reconciliations WHERE id = p_session;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    SELECT ledger_account_id INTO v_ledger FROM bank_accounts WHERE id = v_session.bank_account_id;
    SELECT COALESCE(SUM(line.debit - line.credit), 0) INTO v_book
    FROM journal_lines AS line
    JOIN journals ON journals.id = line.journal_id
    WHERE journals.company_id = v_session.company_id
      AND journals.state = 'posted'
      AND line.account_id = v_ledger
      AND journals.accounting_date <= v_session.period_end;
    SELECT period_end, snapshot INTO v_previous_end, v_snapshot
    FROM bank_reconciliations
    WHERE bank_account_id = v_session.bank_account_id
      AND company_id = v_session.company_id
      AND status = 'finalized'
      AND id <> v_session.id
    ORDER BY period_end DESC
    LIMIT 1;
    FOR v_line IN
        SELECT line.id, line.debit, line.credit
        FROM journal_lines AS line
        JOIN journals ON journals.id = line.journal_id
        WHERE journals.company_id = v_session.company_id
          AND journals.state = 'posted'
          AND line.account_id = v_ledger
          AND journals.accounting_date <= v_session.period_end
          AND (
                (v_previous_end IS NULL AND journals.accounting_date >= v_session.period_start)
                OR (v_previous_end IS NOT NULL AND journals.accounting_date > v_previous_end)
          )
    LOOP
        v_remaining := bank_line_open_amount(v_line.id);
        IF v_remaining > 0 THEN
            IF v_line.debit > 0 THEN
                v_deposits := v_deposits + v_remaining;
            ELSE
                v_payments := v_payments + v_remaining;
            END IF;
            v_seen := array_append(v_seen, v_line.id);
        END IF;
    END LOOP;
    IF v_snapshot IS NOT NULL THEN
        FOR carried IN SELECT value FROM jsonb_array_elements(COALESCE(v_snapshot->'outstanding', '[]'::jsonb))
        LOOP
            IF (carried->>'journal_line_id')::uuid = ANY(v_seen) THEN
                CONTINUE;
            END IF;
            v_remaining := bank_line_open_amount((carried->>'journal_line_id')::uuid);
            IF v_remaining > 0 THEN
                v_side := carried->>'direction';
                IF v_side = 'deposit' THEN
                    v_deposits := v_deposits + v_remaining;
                ELSE
                    v_payments := v_payments + v_remaining;
                END IF;
                v_seen := array_append(v_seen, (carried->>'journal_line_id')::uuid);
            END IF;
        END LOOP;
    END IF;
    SELECT COALESCE(SUM(signed_amount), 0) INTO v_movement
    FROM bank_statement_lines
    WHERE bank_account_id = v_session.bank_account_id
      AND company_id = v_session.company_id
      AND status = 'accepted'
      AND duplicate_status <> 'rejected_by_review'
      AND booking_date BETWEEN v_session.period_start AND v_session.period_end;
    SELECT COUNT(*) INTO unaccounted_lines
    FROM bank_statement_lines AS statement
    WHERE statement.bank_account_id = v_session.bank_account_id
      AND statement.company_id = v_session.company_id
      AND statement.status = 'accepted'
      AND statement.duplicate_status IN ('clear', 'accepted_by_review')
      AND statement.booking_date BETWEEN v_session.period_start AND v_session.period_end
      AND statement.signed_amount IS DISTINCT FROM COALESCE((
            SELECT SUM(match.amount * match.book_sign)
            FROM bank_matches AS match
            WHERE match.statement_line_id = statement.id
              AND match.reconciliation_id = v_session.id
      ), 0);
    SELECT COUNT(*) INTO unresolved_duplicates
    FROM bank_statement_lines
    WHERE bank_account_id = v_session.bank_account_id
      AND company_id = v_session.company_id
      AND status = 'accepted'
      AND duplicate_status = 'suspected'
      AND booking_date BETWEEN v_session.period_start AND v_session.period_end;
    book_balance := v_book;
    outstanding_deposits := v_deposits;
    outstanding_payments := v_payments;
    difference := v_book - v_session.closing_balance - v_deposits + v_payments;
    arithmetic_ok := v_session.opening_balance + v_movement = v_session.closing_balance;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION match_bank_lines(
    p_company uuid,
    p_actor uuid,
    p_session uuid,
    p_links jsonb
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_session bank_reconciliations%ROWTYPE;
    v_ledger uuid;
    element jsonb;
    v_statement bank_statement_lines%ROWTYPE;
    v_debit numeric;
    v_credit numeric;
    v_journal_state text;
    v_journal_company uuid;
    v_account uuid;
    v_amount numeric;
    v_sign smallint;
    v_open numeric;
    v_net numeric;
BEGIN
    SELECT * INTO v_session FROM bank_reconciliations WHERE id = p_session AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_session.status = 'finalized' THEN
        RAISE EXCEPTION 'reconciliation_finalized' USING ERRCODE = '23514';
    END IF;
    SELECT ledger_account_id INTO v_ledger FROM bank_accounts WHERE id = v_session.bank_account_id;
    PERFORM pg_advisory_xact_lock(hashtextextended(v_ledger::text, 79));
    FOR element IN SELECT value FROM jsonb_array_elements(COALESCE(p_links, '[]'::jsonb))
    LOOP
        v_amount := (element->>'amount')::numeric;
        IF v_amount IS NULL OR v_amount <= 0 OR scale(v_amount) > 3 THEN
            RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO v_statement
        FROM bank_statement_lines
        WHERE id = (element->>'statement_line_id')::uuid
        FOR UPDATE;
        IF NOT FOUND
           OR v_statement.company_id <> p_company
           OR v_statement.bank_account_id <> v_session.bank_account_id
           OR v_statement.status <> 'accepted'
           OR v_statement.duplicate_status NOT IN ('clear', 'accepted_by_review') THEN
            RAISE EXCEPTION 'statement_line' USING ERRCODE = '23514';
        END IF;
        IF EXISTS (
            SELECT 1 FROM bank_matches
            WHERE statement_line_id = v_statement.id AND reconciliation_id <> v_session.id
        ) THEN
            RAISE EXCEPTION 'statement_already_matched' USING ERRCODE = '23514';
        END IF;
        SELECT line.debit, line.credit, line.account_id, journals.state, journals.company_id
        INTO v_debit, v_credit, v_account, v_journal_state, v_journal_company
        FROM journal_lines AS line
        JOIN journals ON journals.id = line.journal_id
        WHERE line.id = (element->>'journal_line_id')::uuid
        FOR UPDATE OF line;
        IF v_journal_company IS DISTINCT FROM p_company THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        IF v_journal_state IS DISTINCT FROM 'posted' THEN
            RAISE EXCEPTION 'matching_draft' USING ERRCODE = '23514';
        END IF;
        IF v_account IS DISTINCT FROM v_ledger THEN
            RAISE EXCEPTION 'cross_bank' USING ERRCODE = '23514';
        END IF;
        IF v_debit > 0 THEN
            v_sign := 1;
        ELSE
            v_sign := -1;
        END IF;
        v_open := bank_line_open_amount((element->>'journal_line_id')::uuid);
        IF v_amount > v_open THEN
            RAISE EXCEPTION 'overmatch' USING ERRCODE = '23514';
        END IF;
        BEGIN
            INSERT INTO bank_matches (
                company_id, reconciliation_id, statement_line_id, journal_line_id, amount, book_sign, created_by
            ) VALUES (
                p_company, v_session.id, v_statement.id, (element->>'journal_line_id')::uuid,
                v_amount, v_sign, p_actor
            );
        EXCEPTION
            WHEN unique_violation THEN
                RAISE EXCEPTION 'overmatch' USING ERRCODE = '23514';
        END;
        SELECT COALESCE(SUM(amount * book_sign), 0) INTO v_net
        FROM bank_matches
        WHERE statement_line_id = v_statement.id AND reconciliation_id = v_session.id;
        IF (v_statement.signed_amount > 0 AND (v_net < 0 OR v_net > v_statement.signed_amount))
           OR (v_statement.signed_amount < 0 AND (v_net > 0 OR v_net < v_statement.signed_amount)) THEN
            IF (v_statement.signed_amount > 0 AND v_net < 0) OR (v_statement.signed_amount < 0 AND v_net > 0) THEN
                RAISE EXCEPTION 'wrong_sign' USING ERRCODE = '23514';
            END IF;
            RAISE EXCEPTION 'overmatch' USING ERRCODE = '23514';
        END IF;
    END LOOP;
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_lines_matched', 'success', p_actor, p_company, 'bank lines matched');
END;
$$;

CREATE FUNCTION unmatch_bank_line(p_company uuid, p_actor uuid, p_match uuid) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_session uuid;
    v_status text;
BEGIN
    SELECT match.reconciliation_id, session.status
    INTO v_session, v_status
    FROM bank_matches AS match
    JOIN bank_reconciliations AS session ON session.id = match.reconciliation_id
    WHERE match.id = p_match AND match.company_id = p_company
    FOR UPDATE OF match;
    IF v_session IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_status = 'finalized' THEN
        RAISE EXCEPTION 'reconciliation_finalized' USING ERRCODE = '23514';
    END IF;
    DELETE FROM bank_matches WHERE id = p_match;
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_match_removed', 'success', p_actor, p_company, 'bank match removed');
END;
$$;

CREATE FUNCTION reconciliation_snapshot(p_session uuid) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_figures record;
    v_outstanding jsonb;
    v_matches jsonb;
    v_session bank_reconciliations%ROWTYPE;
    v_ledger uuid;
    v_previous_end date;
BEGIN
    SELECT * INTO v_figures FROM bank_reconciliation_figures(p_session);
    SELECT * INTO v_session FROM bank_reconciliations WHERE id = p_session;
    SELECT ledger_account_id INTO v_ledger FROM bank_accounts WHERE id = v_session.bank_account_id;
    SELECT period_end INTO v_previous_end
    FROM bank_reconciliations
    WHERE bank_account_id = v_session.bank_account_id
      AND status = 'finalized'
      AND id <> p_session
    ORDER BY period_end DESC
    LIMIT 1;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'journal_line_id', line.id,
        'amount', bank_line_open_amount(line.id),
        'direction', CASE WHEN line.debit > 0 THEN 'deposit' ELSE 'payment' END
    )), '[]'::jsonb) INTO v_outstanding
    FROM journal_lines AS line
    JOIN journals ON journals.id = line.journal_id
    WHERE journals.company_id = v_session.company_id
      AND journals.state = 'posted'
      AND line.account_id = v_ledger
      AND journals.accounting_date <= v_session.period_end
      AND bank_line_open_amount(line.id) > 0
      AND (
            (v_previous_end IS NULL AND journals.accounting_date >= v_session.period_start)
            OR (v_previous_end IS NOT NULL AND journals.accounting_date > v_previous_end)
            OR line.id IN (
                SELECT (item->>'journal_line_id')::uuid
                FROM jsonb_array_elements(COALESCE((
                    SELECT snapshot->'outstanding'
                    FROM bank_reconciliations
                    WHERE bank_account_id = v_session.bank_account_id
                      AND status = 'finalized'
                      AND id <> p_session
                    ORDER BY period_end DESC
                    LIMIT 1
                ), '[]'::jsonb)) AS item
            )
      );
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'statement_line_id', statement_line_id,
        'journal_line_id', journal_line_id,
        'amount', amount,
        'book_sign', book_sign
    )), '[]'::jsonb) INTO v_matches
    FROM bank_matches WHERE reconciliation_id = p_session;
    RETURN jsonb_build_object(
        'book_balance', v_figures.book_balance,
        'opening_balance', v_session.opening_balance,
        'closing_balance', v_session.closing_balance,
        'outstanding_deposits', v_figures.outstanding_deposits,
        'outstanding_payments', v_figures.outstanding_payments,
        'difference', v_figures.difference,
        'outstanding', v_outstanding,
        'matches', v_matches
    );
END;
$$;

CREATE FUNCTION finalize_bank_reconciliation(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_session uuid
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_session bank_reconciliations%ROWTYPE;
    v_figures record;
    v_previous_end date;
    v_previous_close numeric;
    v_snapshot jsonb;
BEGIN
    v_existing := banking_existing_document(p_company, 'finalize_reconciliation', p_key, p_fingerprint);
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    SELECT * INTO v_session FROM bank_reconciliations WHERE id = p_session AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_session.status = 'finalized' THEN
        RAISE EXCEPTION 'reconciliation_finalized' USING ERRCODE = '23514';
    END IF;
    SELECT period_end, closing_balance INTO v_previous_end, v_previous_close
    FROM bank_reconciliations
    WHERE bank_account_id = v_session.bank_account_id
      AND company_id = p_company
      AND status = 'finalized'
      AND id <> v_session.id
    ORDER BY period_end DESC
    LIMIT 1;
    IF v_previous_end IS NOT NULL AND v_session.opening_balance IS DISTINCT FROM v_previous_close THEN
        RAISE EXCEPTION 'statement_continuity' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM bank_reconciliations
        WHERE bank_account_id = v_session.bank_account_id
          AND company_id = p_company
          AND status = 'finalized'
          AND id <> v_session.id
          AND daterange(period_start, period_end, '[]')
              && daterange(v_session.period_start, v_session.period_end, '[]')
    ) THEN
        RAISE EXCEPTION 'statement_overlap' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO v_figures FROM bank_reconciliation_figures(v_session.id);
    IF NOT v_figures.arithmetic_ok THEN
        RAISE EXCEPTION 'statement_arithmetic' USING ERRCODE = '23514';
    END IF;
    IF v_figures.unresolved_duplicates > 0 THEN
        RAISE EXCEPTION 'duplicate_unresolved' USING ERRCODE = '23514';
    END IF;
    IF v_figures.unaccounted_lines > 0 THEN
        RAISE EXCEPTION 'statement_unaccounted' USING ERRCODE = '23514';
    END IF;
    IF v_figures.difference <> 0 THEN
        RAISE EXCEPTION 'reconciliation_difference' USING ERRCODE = '23514';
    END IF;
    v_snapshot := reconciliation_snapshot(v_session.id);
    UPDATE bank_reconciliations
    SET status = 'finalized',
        difference = v_figures.difference,
        snapshot = v_snapshot,
        finalized_by = p_actor,
        finalized_at = now()
    WHERE id = v_session.id;
    INSERT INTO bank_reconciliation_history (reconciliation_id, company_id, snapshot, status, recorded_by)
    VALUES (v_session.id, p_company, v_snapshot, 'finalized', p_actor);
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, 'finalize_reconciliation', p_key, p_fingerprint, v_session.id);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_reconciliation_finalized', 'success', p_actor, p_company, 'reconciliation finalized');
    RETURN v_session.id;
END;
$$;

CREATE FUNCTION reopen_bank_reconciliation(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_session uuid,
    p_reason text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_status text;
    v_snapshot jsonb;
BEGIN
    v_existing := banking_existing_document(p_company, 'reopen_reconciliation', p_key, p_fingerprint);
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    IF p_reason IS NULL OR char_length(btrim(p_reason)) NOT BETWEEN 8 AND 200 THEN
        RAISE EXCEPTION 'reopen_reason' USING ERRCODE = '23514';
    END IF;
    SELECT status, snapshot INTO v_status, v_snapshot
    FROM bank_reconciliations
    WHERE id = p_session AND company_id = p_company
    FOR UPDATE;
    IF v_status IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_status IS DISTINCT FROM 'finalized' OR v_snapshot IS NULL THEN
        RAISE EXCEPTION 'reconciliation_finalized' USING ERRCODE = '23514';
    END IF;
    INSERT INTO bank_reconciliation_history (reconciliation_id, company_id, snapshot, status, recorded_by)
    VALUES (p_session, p_company, v_snapshot, 'reopened', p_actor);
    UPDATE bank_reconciliations
    SET status = 'reopened',
        reopened_by = p_actor,
        reopened_at = now(),
        reopen_reason = btrim(p_reason)
    WHERE id = p_session;
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, 'reopen_reconciliation', p_key, p_fingerprint, p_session);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('bank_reconciliation_reopened', 'success', p_actor, p_company, left(btrim(p_reason), 200));
    RETURN p_session;
END;
$$;

CREATE TABLE cheques (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    direction text NOT NULL,
    cheque_number text NOT NULL,
    bank_account_id uuid REFERENCES bank_accounts (id),
    organization_id uuid REFERENCES organizations (id),
    amount numeric(20, 3) NOT NULL,
    issue_date date,
    due_date date,
    clearance_date date,
    source_kind text,
    source_id uuid,
    status text NOT NULL DEFAULT 'recorded',
    notes text,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT cheques_direction_check CHECK (direction IN ('incoming', 'outgoing')),
    CONSTRAINT cheques_status_check CHECK (
        status IN (
            'recorded', 'issued', 'received', 'deposited', 'cleared',
            'bounced', 'cancelled', 'stopped', 'replaced'
        )
    ),
    CONSTRAINT cheques_amount_check CHECK (amount > 0 AND scale(amount) <= 3),
    CONSTRAINT cheques_number_check CHECK (char_length(btrim(cheque_number)) BETWEEN 1 AND 40),
    UNIQUE (company_id, direction, bank_account_id, cheque_number)
);

CREATE TABLE cheque_status_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    cheque_id uuid NOT NULL REFERENCES cheques (id) ON DELETE CASCADE,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    from_status text,
    to_status text NOT NULL,
    reason text,
    actor_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    occurred_at timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION save_cheque(
    p_company uuid,
    p_actor uuid,
    p_key text,
    p_fingerprint text,
    p_id uuid,
    p_direction text,
    p_number text,
    p_bank uuid,
    p_organization uuid,
    p_amount numeric,
    p_issue date,
    p_due date,
    p_source_kind text,
    p_source uuid,
    p_notes text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_existing uuid;
    v_id uuid;
BEGIN
    v_existing := banking_existing_document(p_company, 'save_cheque', p_key, p_fingerprint);
    IF v_existing IS NOT NULL THEN
        RETURN v_existing;
    END IF;
    IF p_direction NOT IN ('incoming', 'outgoing')
       OR p_number IS NULL OR char_length(btrim(p_number)) NOT BETWEEN 1 AND 40
       OR p_amount IS NULL OR p_amount <= 0 OR scale(p_amount) > 3 THEN
        RAISE EXCEPTION 'cheque_fields' USING ERRCODE = '23514';
    END IF;
    IF p_bank IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM bank_accounts WHERE id = p_bank AND company_id = p_company
    ) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF p_organization IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM organizations WHERE id = p_organization AND company_id = p_company
    ) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF p_id IS NULL THEN
        INSERT INTO cheques (
            company_id, direction, cheque_number, bank_account_id, organization_id, amount,
            issue_date, due_date, source_kind, source_id, notes, created_by
        ) VALUES (
            p_company, p_direction, btrim(p_number), p_bank, p_organization, p_amount,
            p_issue, p_due, NULLIF(p_source_kind, ''), p_source,
            NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor
        ) RETURNING id INTO v_id;
        INSERT INTO cheque_status_events (cheque_id, company_id, from_status, to_status, reason, actor_user_id)
        VALUES (v_id, p_company, NULL, 'recorded', 'Recorded. This does not post to the ledger.', p_actor);
    ELSE
        UPDATE cheques
        SET direction = p_direction,
            cheque_number = btrim(p_number),
            bank_account_id = p_bank,
            organization_id = p_organization,
            amount = p_amount,
            issue_date = p_issue,
            due_date = p_due,
            source_kind = NULLIF(p_source_kind, ''),
            source_id = p_source,
            notes = NULLIF(btrim(COALESCE(p_notes, '')), ''),
            updated_at = now()
        WHERE id = p_id AND company_id = p_company;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        v_id := p_id;
    END IF;
    INSERT INTO banking_idempotency_keys (company_id, action, idempotency_key, request_fingerprint, document_id)
    VALUES (p_company, 'save_cheque', p_key, p_fingerprint, v_id);
    RETURN v_id;
END;
$$;

CREATE FUNCTION set_cheque_status(
    p_company uuid,
    p_actor uuid,
    p_cheque uuid,
    p_status text,
    p_clearance date,
    p_reason text
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_from text;
BEGIN
    IF p_status NOT IN (
        'recorded', 'issued', 'received', 'deposited', 'cleared',
        'bounced', 'cancelled', 'stopped', 'replaced'
    ) OR p_reason IS NULL OR char_length(btrim(p_reason)) NOT BETWEEN 8 AND 200 THEN
        RAISE EXCEPTION 'cheque_status' USING ERRCODE = '23514';
    END IF;
    SELECT status INTO v_from FROM cheques WHERE id = p_cheque AND company_id = p_company FOR UPDATE;
    IF v_from IS NULL THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    UPDATE cheques
    SET status = p_status,
        clearance_date = CASE WHEN p_status = 'cleared' THEN p_clearance ELSE clearance_date END,
        updated_at = now()
    WHERE id = p_cheque;
    INSERT INTO cheque_status_events (cheque_id, company_id, from_status, to_status, reason, actor_user_id)
    VALUES (p_cheque, p_company, v_from, p_status, btrim(p_reason), p_actor);
    INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
    VALUES ('cheque_status_changed', 'success', p_actor, p_company, left(btrim(p_reason), 200));
END;
$$;

CREATE TRIGGER bank_accounts_block_delete
BEFORE DELETE ON bank_accounts
FOR EACH ROW EXECUTE FUNCTION bank_accounts_block_delete();

ALTER TABLE document_attachments DROP CONSTRAINT document_attachments_kind_check;
ALTER TABLE document_attachments
    ADD CONSTRAINT document_attachments_kind_check CHECK (
        source_kind IN (
            'supplier_bill',
            'direct_expense',
            'supplier_payment',
            'customer_invoice',
            'customer_receipt',
            'bank_transfer',
            'cheque'
        )
    );

CREATE FUNCTION save_bank_account_as_session(
    p_company uuid, p_token_hash bytea, p_id uuid, p_display_name text, p_bank_name text,
    p_holder text, p_number text, p_iban text, p_ledger uuid, p_notes text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'manage_accounting');
    RETURN public.save_bank_account(p_company, v_actor, p_id, p_display_name, p_bank_name, p_holder, p_number, p_iban, p_ledger, p_notes);
END $$;

CREATE FUNCTION deactivate_bank_account_as_session(p_company uuid, p_token_hash bytea, p_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'manage_accounting');
    PERFORM public.deactivate_bank_account(p_company, v_actor, p_id);
END $$;

CREATE FUNCTION post_bank_transfer_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_mode text,
    p_source_bank uuid, p_destination_bank uuid, p_source_ledger uuid, p_destination_ledger uuid,
    p_amount numeric, p_date date, p_reference text, p_notes text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.post_bank_transfer(
        p_company, v_actor, p_key, p_fingerprint, p_mode, p_source_bank, p_destination_bank,
        p_source_ledger, p_destination_ledger, p_amount, p_date, p_reference, p_notes, NULL
    );
END $$;

CREATE FUNCTION save_bank_transfer_draft_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_mode text,
    p_source_bank uuid, p_destination_bank uuid, p_source_ledger uuid, p_destination_ledger uuid,
    p_amount numeric, p_date date, p_reference text, p_notes text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.save_bank_transfer_draft(
        p_company, v_actor, p_key, p_fingerprint, p_mode, p_source_bank, p_destination_bank,
        p_source_ledger, p_destination_ledger, p_amount, p_date, p_reference, p_notes
    );
END $$;

CREATE FUNCTION post_saved_bank_transfer_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_transfer uuid, p_mode text,
    p_source_bank uuid, p_destination_bank uuid, p_source_ledger uuid, p_destination_ledger uuid,
    p_amount numeric, p_date date, p_reference text, p_notes text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.post_bank_transfer(
        p_company, v_actor, p_key, p_fingerprint, p_mode, p_source_bank, p_destination_bank,
        p_source_ledger, p_destination_ledger, p_amount, p_date, p_reference, p_notes, p_transfer
    );
END $$;

CREATE FUNCTION clear_bank_transfer_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_transfer uuid, p_date date
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.clear_bank_transfer(p_company, v_actor, p_key, p_fingerprint, p_transfer, p_date);
END $$;

CREATE FUNCTION reverse_bank_transfer_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_transfer uuid, p_date date, p_reason text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.reverse_bank_transfer(p_company, v_actor, p_key, p_fingerprint, p_transfer, p_date, p_reason);
END $$;

CREATE FUNCTION post_bank_charge_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_bank uuid, p_amount numeric, p_date date, p_notes text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.post_bank_adjustment(p_company, v_actor, p_key, p_fingerprint, 'post_bank_charge', 'charge', p_bank, p_amount, p_date, p_notes);
END $$;

CREATE FUNCTION post_bank_interest_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_bank uuid, p_amount numeric, p_date date, p_notes text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.post_bank_adjustment(p_company, v_actor, p_key, p_fingerprint, 'post_bank_interest', 'interest', p_bank, p_amount, p_date, p_notes);
END $$;

CREATE FUNCTION import_bank_statement_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_bank uuid,
    p_file_name text, p_file_sha256 text, p_metadata jsonb, p_rows jsonb
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.import_bank_statement(p_company, v_actor, p_key, p_fingerprint, p_bank, p_file_name, p_file_sha256, p_metadata, p_rows);
END $$;

CREATE FUNCTION review_statement_line_as_session(
    p_company uuid, p_token_hash bytea, p_line uuid, p_decision text, p_note text
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    PERFORM public.review_statement_line(p_company, v_actor, p_line, p_decision, p_note);
END $$;

CREATE FUNCTION save_bank_reconciliation_as_session(
    p_company uuid, p_token_hash bytea, p_id uuid, p_bank uuid, p_start date, p_end date, p_opening numeric, p_closing numeric
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.save_bank_reconciliation(p_company, v_actor, p_id, p_bank, p_start, p_end, p_opening, p_closing);
END $$;

CREATE FUNCTION match_bank_lines_as_session(
    p_company uuid, p_token_hash bytea, p_session uuid, p_links jsonb
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    PERFORM public.match_bank_lines(p_company, v_actor, p_session, p_links);
END $$;

CREATE FUNCTION unmatch_bank_line_as_session(p_company uuid, p_token_hash bytea, p_match uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    PERFORM public.unmatch_bank_line(p_company, v_actor, p_match);
END $$;

CREATE FUNCTION finalize_bank_reconciliation_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_session uuid
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.finalize_bank_reconciliation(p_company, v_actor, p_key, p_fingerprint, p_session);
END $$;

CREATE FUNCTION reopen_bank_reconciliation_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_session uuid, p_reason text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'manage_accounting');
    RETURN public.reopen_bank_reconciliation(p_company, v_actor, p_key, p_fingerprint, p_session, p_reason);
END $$;

CREATE FUNCTION save_cheque_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_fingerprint text, p_id uuid, p_direction text,
    p_number text, p_bank uuid, p_organization uuid, p_amount numeric, p_issue date, p_due date,
    p_source_kind text, p_source uuid, p_notes text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    RETURN public.save_cheque(
        p_company, v_actor, p_key, p_fingerprint, p_id, p_direction, p_number, p_bank, p_organization,
        p_amount, p_issue, p_due, p_source_kind, p_source, p_notes
    );
END $$;

CREATE FUNCTION set_cheque_status_as_session(
    p_company uuid, p_token_hash bytea, p_cheque uuid, p_status text, p_clearance date, p_reason text
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.banking_actor(p_token_hash, p_company, 'write_journals');
    PERFORM public.set_cheque_status(p_company, v_actor, p_cheque, p_status, p_clearance, p_reason);
END $$;

REVOKE ALL ON FUNCTION
    public.banking_actor(bytea, uuid, text),
    public.banking_existing_document(uuid, text, text, text),
    public.assert_bank_ledger(uuid, uuid),
    public.save_bank_account(uuid, uuid, uuid, text, text, text, text, text, uuid, text),
    public.deactivate_bank_account(uuid, uuid, uuid),
    public.assert_transfer_ledger(uuid, uuid, uuid),
    public.post_linked_journal(uuid, uuid, date, text, text, text, uuid, uuid, uuid, text, text, numeric),
    public.post_bank_transfer(uuid, uuid, text, text, text, uuid, uuid, uuid, uuid, numeric, date, text, text, uuid),
    public.save_bank_transfer_draft(uuid, uuid, text, text, text, uuid, uuid, uuid, uuid, numeric, date, text, text),
    public.clear_bank_transfer(uuid, uuid, text, text, uuid, date),
    public.reverse_bank_transfer(uuid, uuid, text, text, uuid, date, text),
    public.post_bank_adjustment(uuid, uuid, text, text, text, text, uuid, numeric, date, text),
    public.import_bank_statement(uuid, uuid, text, text, uuid, text, text, jsonb, jsonb),
    public.review_statement_line(uuid, uuid, uuid, text, text),
    public.save_bank_reconciliation(uuid, uuid, uuid, uuid, date, date, numeric, numeric),
    public.bank_line_open_amount(uuid),
    public.match_bank_lines(uuid, uuid, uuid, jsonb),
    public.unmatch_bank_line(uuid, uuid, uuid),
    public.reconciliation_snapshot(uuid),
    public.finalize_bank_reconciliation(uuid, uuid, text, text, uuid),
    public.reopen_bank_reconciliation(uuid, uuid, text, text, uuid, text),
    public.save_cheque(uuid, uuid, text, text, uuid, text, text, uuid, uuid, numeric, date, date, text, uuid, text),
    public.set_cheque_status(uuid, uuid, uuid, text, date, text),
    public.protect_banking_journal_reversal()
FROM PUBLIC, zoom_app;

GRANT EXECUTE ON FUNCTION public.bank_reconciliation_figures(uuid) TO zoom_app;

DO $$
DECLARE
    fn regprocedure;
BEGIN
    FOR fn IN
        SELECT p.oid::regprocedure
        FROM pg_proc AS p
        JOIN pg_namespace AS n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public'
          AND p.proname IN (
              'save_bank_account_as_session',
              'deactivate_bank_account_as_session',
              'post_bank_transfer_as_session',
              'save_bank_transfer_draft_as_session',
              'post_saved_bank_transfer_as_session',
              'clear_bank_transfer_as_session',
              'reverse_bank_transfer_as_session',
              'post_bank_charge_as_session',
              'post_bank_interest_as_session',
              'import_bank_statement_as_session',
              'review_statement_line_as_session',
              'save_bank_reconciliation_as_session',
              'match_bank_lines_as_session',
              'unmatch_bank_line_as_session',
              'finalize_bank_reconciliation_as_session',
              'reopen_bank_reconciliation_as_session',
              'save_cheque_as_session',
              'set_cheque_status_as_session'
          )
    LOOP
        EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', fn);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO zoom_app', fn);
    END LOOP;
END $$;

REVOKE ALL ON TABLE
    bank_accounts,
    banking_idempotency_keys,
    bank_transfers,
    bank_adjustments,
    bank_statement_imports,
    bank_statement_lines,
    bank_reconciliations,
    bank_reconciliation_history,
    bank_matches,
    cheques,
    cheque_status_events
FROM PUBLIC;

GRANT SELECT ON TABLE
    bank_accounts,
    banking_idempotency_keys,
    bank_transfers,
    bank_adjustments,
    bank_statement_imports,
    bank_statement_lines,
    bank_reconciliations,
    bank_reconciliation_history,
    bank_matches,
    cheques,
    cheque_status_events
TO zoom_app;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
      'save_bank_account_as_session',
      'deactivate_bank_account_as_session',
      'post_bank_transfer_as_session',
      'save_bank_transfer_draft_as_session',
      'post_saved_bank_transfer_as_session',
      'clear_bank_transfer_as_session',
      'reverse_bank_transfer_as_session',
      'post_bank_charge_as_session',
      'post_bank_interest_as_session',
      'import_bank_statement_as_session',
      'review_statement_line_as_session',
      'save_bank_reconciliation_as_session',
      'match_bank_lines_as_session',
      'unmatch_bank_line_as_session',
      'finalize_bank_reconciliation_as_session',
      'reopen_bank_reconciliation_as_session',
      'save_cheque_as_session',
      'set_cheque_status_as_session'
  );
