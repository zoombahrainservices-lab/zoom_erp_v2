-- Record removal. Posted invoices and bills stay in the books and are
-- corrected with credit notes. A posted expense, receipt, or payment is
-- reversed, including its exchange-difference journal. Masters with history
-- are archived. Unused masters can be deleted. Import identity is kept so a
-- removed draft is not recreated by an ordinary retry.

ALTER TABLE organizations ADD COLUMN archived_at timestamptz;
ALTER TABLE accounting_accounts ADD COLUMN archived_at timestamptz;
ALTER TABLE expense_categories ADD COLUMN archived_at timestamptz;
ALTER TABLE asset_categories ADD COLUMN archived_at timestamptz;
ALTER TABLE staff_members ADD COLUMN archived_at timestamptz;
ALTER TABLE assets ADD COLUMN archived_at timestamptz;
ALTER TABLE tax_codes ADD COLUMN archived_at timestamptz;

CREATE INDEX organizations_archived_idx
    ON organizations (company_id)
    WHERE archived_at IS NULL;

ALTER TABLE direct_expenses DROP CONSTRAINT direct_expenses_state_check;
ALTER TABLE direct_expenses
    ADD CONSTRAINT direct_expenses_state_check CHECK (
        state IN ('draft', 'posted', 'cancelled', 'reversed')
    );

ALTER TABLE direct_expenses
    ADD COLUMN reversal_journal_id uuid REFERENCES journals (id),
    ADD COLUMN reversal_date date,
    ADD COLUMN reversal_reason text,
    ADD COLUMN fx_reversal_journal_id uuid;

ALTER TABLE direct_expenses
    ADD CONSTRAINT direct_expenses_reversed_shape CHECK (
        (
            state = 'reversed'
            AND reversal_journal_id IS NOT NULL
            AND reversal_date IS NOT NULL
            AND char_length(btrim(reversal_reason)) BETWEEN 1 AND 200
        )
        OR (
            state <> 'reversed'
            AND reversal_journal_id IS NULL
            AND reversal_date IS NULL
            AND reversal_reason IS NULL
        )
    );

ALTER TABLE import_sessions DROP CONSTRAINT import_sessions_status_check;
ALTER TABLE import_sessions
    ADD CONSTRAINT import_sessions_status_check CHECK (status IN (
        'open', 'uploaded', 'mapped', 'validated', 'approved',
        'committing', 'completed', 'cancelled', 'interrupted', 'removed'
    ));

ALTER TABLE import_external_ids
    ADD COLUMN suppressed boolean NOT NULL DEFAULT false,
    ADD COLUMN suppressed_reason text NOT NULL DEFAULT '';

ALTER TABLE import_external_ids
    ADD CONSTRAINT import_external_ids_suppressed_reason_check CHECK (
        char_length(suppressed_reason) <= 200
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
            'organization', 'accounting_account', 'import_session', 'journal'
        )
    )
);

ALTER TABLE purchase_idempotency_keys
    DROP CONSTRAINT purchase_idempotency_action_check;

ALTER TABLE purchase_idempotency_keys
    ADD CONSTRAINT purchase_idempotency_action_check CHECK (
        action IN (
            'create_bill',
            'create_expense',
            'post_bill',
            'post_payment',
            'allocate_payment',
            'reverse_payment',
            'post_expense',
            'post_party_opening',
            'allocate_opening',
            'reverse_expense'
        )
    );

CREATE TABLE record_action_keys (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    idempotency_key text NOT NULL,
    request_fingerprint text NOT NULL,
    result jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, idempotency_key),
    CONSTRAINT record_action_keys_key_check CHECK (char_length(idempotency_key) BETWEEN 8 AND 80),
    CONSTRAINT record_action_keys_fingerprint_check CHECK (char_length(request_fingerprint) BETWEEN 1 AND 4000)
);

CREATE FUNCTION organization_usage(p_company uuid, p_org uuid) RETURNS integer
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
    )::integer;
$$;

CREATE FUNCTION journal_is_bank_matched(p_journal uuid) RETURNS boolean
LANGUAGE sql
STABLE
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM bank_matches AS match
        JOIN journal_lines AS line ON line.id = match.journal_line_id
        WHERE line.journal_id = p_journal
    );
$$;

CREATE OR REPLACE FUNCTION protect_sales_journal_reversal() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    original_kind text;
    correction_uuid uuid;
BEGIN
    IF NEW.reversal_of_journal_id IS NULL OR NEW.state IS DISTINCT FROM 'posted' THEN
        RETURN NEW;
    END IF;
    SELECT source_kind INTO original_kind FROM journals WHERE id = NEW.reversal_of_journal_id;
    IF journal_is_bank_matched(NEW.reversal_of_journal_id) THEN
        RAISE EXCEPTION 'bank_matched' USING ERRCODE = '23514';
    END IF;
    IF original_kind = 'sales_invoice' THEN
        RAISE EXCEPTION 'credit_note_required' USING ERRCODE = '23514';
    END IF;
    IF original_kind = 'supplier_bill' THEN
        RAISE EXCEPTION 'supplier_credit_required' USING ERRCODE = '23514';
    END IF;
    IF original_kind = 'direct_expense' THEN
        IF current_setting('zoom.allow_expense_reversal', true) IS DISTINCT FROM '1' THEN
            RAISE EXCEPTION 'expense_correction_unconfigured' USING ERRCODE = '23514';
        END IF;
        UPDATE direct_expenses
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE supplier_payment_allocations
        SET release_date = NEW.accounting_date
        WHERE expense_id IN (
            SELECT id FROM direct_expenses WHERE journal_id = NEW.reversal_of_journal_id
        ) AND release_date IS NULL;
    END IF;
    IF original_kind IN ('customer_credit', 'customer_charge') THEN
        SELECT id INTO correction_uuid FROM customer_corrections
        WHERE journal_id = NEW.reversal_of_journal_id;
        IF EXISTS (
            SELECT 1 FROM customer_refund_applications a
            JOIN customer_refunds r ON r.id = a.refund_id
            WHERE a.correction_id = correction_uuid AND r.state = 'posted' AND a.release_date IS NULL
        ) THEN
            RAISE EXCEPTION 'refund_applied' USING ERRCODE = '23514';
        END IF;
        UPDATE customer_corrections
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE customer_credit_allocations
        SET release_date = NEW.accounting_date
        WHERE correction_id = correction_uuid AND release_date IS NULL;
        UPDATE receipt_allocations
        SET release_date = NEW.accounting_date
        WHERE correction_id = correction_uuid AND release_date IS NULL;
    END IF;
    IF original_kind IN ('supplier_credit', 'supplier_charge') THEN
        SELECT id INTO correction_uuid FROM supplier_corrections
        WHERE journal_id = NEW.reversal_of_journal_id;
        IF EXISTS (
            SELECT 1 FROM supplier_refund_applications a
            JOIN supplier_refunds r ON r.id = a.refund_id
            WHERE a.correction_id = correction_uuid AND r.state = 'posted' AND a.release_date IS NULL
        ) THEN
            RAISE EXCEPTION 'refund_applied' USING ERRCODE = '23514';
        END IF;
        UPDATE supplier_corrections
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE supplier_credit_allocations
        SET release_date = NEW.accounting_date
        WHERE correction_id = correction_uuid AND release_date IS NULL;
        UPDATE supplier_payment_allocations
        SET release_date = NEW.accounting_date
        WHERE correction_id = correction_uuid AND release_date IS NULL;
    END IF;
    IF original_kind = 'customer_refund' THEN
        UPDATE customer_refunds
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE customer_refund_applications
        SET release_date = NEW.accounting_date
        WHERE refund_id IN (
            SELECT id FROM customer_refunds WHERE journal_id = NEW.reversal_of_journal_id
        ) AND release_date IS NULL;
    END IF;
    IF original_kind = 'supplier_refund' THEN
        UPDATE supplier_refunds
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE supplier_refund_applications
        SET release_date = NEW.accounting_date
        WHERE refund_id IN (
            SELECT id FROM supplier_refunds WHERE journal_id = NEW.reversal_of_journal_id
        ) AND release_date IS NULL;
    END IF;
    IF original_kind = 'customer_receipt' THEN
        IF EXISTS (
            SELECT 1 FROM customer_refund_applications a
            JOIN customer_refunds r ON r.id = a.refund_id
            JOIN customer_receipts receipt ON receipt.id = a.receipt_id
            WHERE receipt.journal_id = NEW.reversal_of_journal_id
              AND r.state = 'posted' AND a.release_date IS NULL
        ) THEN
            RAISE EXCEPTION 'refund_applied' USING ERRCODE = '23514';
        END IF;
        UPDATE customer_receipts
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE receipt_allocations AS allocation
        SET release_date = NEW.accounting_date
        FROM customer_receipts AS receipt
        WHERE receipt.journal_id = NEW.reversal_of_journal_id
          AND allocation.receipt_id = receipt.id
          AND allocation.release_date IS NULL;
    END IF;
    IF original_kind = 'supplier_payment' THEN
        IF EXISTS (
            SELECT 1 FROM supplier_refund_applications a
            JOIN supplier_refunds r ON r.id = a.refund_id
            JOIN supplier_payments payment ON payment.id = a.payment_id
            WHERE payment.journal_id = NEW.reversal_of_journal_id
              AND r.state = 'posted' AND a.release_date IS NULL
        ) THEN
            RAISE EXCEPTION 'refund_applied' USING ERRCODE = '23514';
        END IF;
        UPDATE supplier_payments
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date,
            reversal_reason = COALESCE(NEW.reversal_reason, '')
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
        UPDATE supplier_payment_allocations
        SET release_date = NEW.accounting_date
        WHERE payment_id IN (
            SELECT id FROM supplier_payments WHERE journal_id = NEW.reversal_of_journal_id
        ) AND release_date IS NULL;
    END IF;
    IF original_kind = 'party_opening' THEN
        UPDATE party_openings
        SET state = 'reversed',
            reversal_journal_id = NEW.id,
            reversal_date = NEW.accounting_date
        WHERE journal_id = NEW.reversal_of_journal_id AND state = 'posted';
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION reverse_direct_expense(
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

CREATE FUNCTION reverse_direct_expense_as_session(
    p_company uuid,
    p_expense uuid,
    p_token_hash bytea,
    p_key text,
    p_date date,
    p_reason text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'expense', p_expense);
    RETURN public.reverse_direct_expense(p_company, p_expense, v_actor, p_key, p_date, p_reason);
END;
$$;

CREATE FUNCTION delete_unused_organization(
    p_company uuid,
    p_org uuid,
    p_actor uuid
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    entry organizations%ROWTYPE;
BEGIN
    SELECT * INTO entry
    FROM organizations
    WHERE id = p_org AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF organization_usage(p_company, p_org) > 0 THEN
        RAISE EXCEPTION 'record_has_history' USING ERRCODE = '23514';
    END IF;
    UPDATE import_external_ids
    SET suppressed = true,
        suppressed_reason = 'record_removed'
    WHERE company_id = p_company AND record_id = p_org;
    BEGIN
        DELETE FROM organizations WHERE id = p_org AND company_id = p_company;
    EXCEPTION
        WHEN foreign_key_violation THEN
            RAISE EXCEPTION 'record_has_history' USING ERRCODE = '23514';
    END;
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, document_kind, document_id, detail
    ) VALUES (
        'organization_deleted', 'success', p_actor, p_company,
        'organization', p_org, left(entry.name, 200)
    );
    RETURN entry.name;
END;
$$;

CREATE FUNCTION remove_document_link(
    p_company uuid,
    p_link uuid,
    p_actor uuid
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    document uuid;
BEGIN
    SELECT document_id INTO document
    FROM asset_document_links
    WHERE id = p_link AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    DELETE FROM asset_document_links WHERE id = p_link AND company_id = p_company;
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, document_kind, document_id, detail
    ) VALUES (
        'document_link_removed', 'success', p_actor, p_company,
        'asset_document', document, 'link removed; stored file kept'
    );
    RETURN document;
END;
$$;

CREATE FUNCTION delete_unused_account(
    p_company uuid,
    p_account uuid,
    p_actor uuid
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    entry accounting_accounts%ROWTYPE;
BEGIN
    SELECT * INTO entry
    FROM accounting_accounts
    WHERE id = p_account AND company_id = p_company
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF EXISTS (SELECT 1 FROM journal_lines WHERE account_id = entry.id)
       OR EXISTS (SELECT 1 FROM control_accounts WHERE account_id = entry.id)
       OR entry.classification_locked THEN
        RAISE EXCEPTION 'account_referenced' USING ERRCODE = '23514';
    END IF;
    BEGIN
        DELETE FROM accounting_accounts WHERE id = entry.id AND company_id = p_company;
    EXCEPTION
        WHEN foreign_key_violation THEN
            RAISE EXCEPTION 'account_referenced' USING ERRCODE = '23514';
    END;
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, document_kind, document_id, detail
    ) VALUES (
        'account_deleted', 'success', p_actor, p_company,
        'accounting_account', p_account, left(entry.code || ' ' || entry.name, 200)
    );
    RETURN entry.code || ' ' || entry.name;
END;
$$;

CREATE FUNCTION delete_unused_staff(p_company uuid, p_staff uuid, p_actor uuid) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    entry staff_members%ROWTYPE;
BEGIN
    SELECT * INTO entry FROM staff_members
    WHERE id = p_staff AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF EXISTS (SELECT 1 FROM staff_attendance WHERE company_id = p_company AND staff_id = p_staff)
       OR EXISTS (
            SELECT 1 FROM asset_document_links
            WHERE company_id = p_company AND record_kind = 'staff_member' AND record_id = p_staff
       ) THEN
        RAISE EXCEPTION 'record_has_history' USING ERRCODE = '23514';
    END IF;
    BEGIN
        DELETE FROM staff_members WHERE id = p_staff AND company_id = p_company;
    EXCEPTION
        WHEN foreign_key_violation THEN
            RAISE EXCEPTION 'record_has_history' USING ERRCODE = '23514';
    END;
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, document_kind, document_id, detail
    ) VALUES (
        'staff_deleted', 'success', p_actor, p_company, 'staff_member', p_staff, left(entry.name, 200)
    );
    RETURN entry.name;
END;
$$;

CREATE FUNCTION delete_unused_asset(p_company uuid, p_asset uuid, p_actor uuid) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    entry assets%ROWTYPE;
BEGIN
    SELECT * INTO entry FROM assets
    WHERE id = p_asset AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF EXISTS (SELECT 1 FROM asset_assignments WHERE company_id = p_company AND asset_id = p_asset)
       OR EXISTS (SELECT 1 FROM asset_documents WHERE company_id = p_company AND asset_id = p_asset)
       OR EXISTS (SELECT 1 FROM asset_maintenance WHERE company_id = p_company AND asset_id = p_asset)
       OR EXISTS (SELECT 1 FROM asset_cost_allocations WHERE company_id = p_company AND asset_id = p_asset) THEN
        RAISE EXCEPTION 'record_has_history' USING ERRCODE = '23514';
    END IF;
    BEGIN
        DELETE FROM assets WHERE id = p_asset AND company_id = p_company;
    EXCEPTION
        WHEN foreign_key_violation THEN
            RAISE EXCEPTION 'record_has_history' USING ERRCODE = '23514';
    END;
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, document_kind, document_id, detail
    ) VALUES (
        'asset_deleted', 'success', p_actor, p_company, 'asset', p_asset, left(entry.reference || ' ' || entry.name, 200)
    );
    RETURN entry.reference || ' ' || entry.name;
END;
$$;

CREATE FUNCTION delete_unused_category(p_company uuid, p_category uuid, p_actor uuid) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    entry expense_categories%ROWTYPE;
BEGIN
    SELECT * INTO entry FROM expense_categories
    WHERE id = p_category AND company_id = p_company FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF EXISTS (SELECT 1 FROM direct_expenses WHERE company_id = p_company AND category_id = p_category) THEN
        RAISE EXCEPTION 'record_has_history' USING ERRCODE = '23514';
    END IF;
    BEGIN
        DELETE FROM expense_categories WHERE id = p_category AND company_id = p_company;
    EXCEPTION
        WHEN foreign_key_violation THEN
            RAISE EXCEPTION 'record_has_history' USING ERRCODE = '23514';
    END;
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, company_id, detail
    ) VALUES (
        'expense_category_deleted', 'success', p_actor, p_company, left(entry.name, 200)
    );
    RETURN entry.name;
END;
$$;

CREATE FUNCTION delete_open_enquiry(p_company uuid, p_enquiry uuid, p_actor uuid) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    removed integer;
BEGIN
    DELETE FROM enquiries
    WHERE id = p_enquiry AND company_id = p_company AND state = 'open' AND invoice_id IS NULL;
    GET DIAGNOSTICS removed = ROW_COUNT;
    IF removed = 1 THEN
        INSERT INTO security_audit_events (
            event_type, outcome, actor_user_id, company_id, detail
        ) VALUES (
            'enquiry_deleted', 'success', p_actor, p_company, 'open enquiry removed'
        );
    END IF;
    RETURN removed = 1;
END;
$$;

REVOKE ALL ON FUNCTION organization_usage(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION journal_is_bank_matched(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_direct_expense(uuid, uuid, uuid, text, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION reverse_direct_expense_as_session(uuid, uuid, bytea, text, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION delete_unused_organization(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION remove_document_link(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION delete_unused_account(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION delete_unused_staff(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION delete_unused_asset(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION delete_unused_category(uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION delete_open_enquiry(uuid, uuid, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION organization_usage(uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION journal_is_bank_matched(uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION reverse_direct_expense_as_session(uuid, uuid, bytea, text, date, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION delete_unused_organization(uuid, uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION remove_document_link(uuid, uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION delete_unused_account(uuid, uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION delete_unused_staff(uuid, uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION delete_unused_asset(uuid, uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION delete_unused_category(uuid, uuid, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION delete_open_enquiry(uuid, uuid, uuid) TO zoom_app;

REVOKE ALL ON TABLE record_action_keys FROM PUBLIC;
GRANT SELECT, INSERT ON record_action_keys TO zoom_app;
