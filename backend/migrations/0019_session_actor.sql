-- Posting and administration entry points derive the actor from a login session.
-- zoom_app cannot insert sessions or pass another user's id.
-- The session proof is HMAC-SHA256 (RFC 2104) over the user, token hash, and
-- lifetimes, using a key held by the API process and stored only in app_private.
-- This does not resist a migrator, a superuser, or disclosure of that key.
-- The previous SECURITY DEFINER bodies remain the posting implementation.
-- zoom_app can no longer execute them.

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'app_private') THEN
        RAISE EXCEPTION 'app_private is missing. Run scripts/Apply-Migrations.ps1 before this migration.';
    END IF;
    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc AS p
        JOIN pg_namespace AS n ON n.oid = p.pronamespace
        WHERE n.nspname = 'app_private' AND p.proname = 'hmac'
    ) THEN
        RAISE EXCEPTION 'pgcrypto is not installed in app_private. Run scripts/Apply-Migrations.ps1 before this migration.';
    END IF;
END $$;

REVOKE ALL ON SCHEMA app_private FROM PUBLIC;
GRANT USAGE ON SCHEMA app_private TO zoom_migrator;

CREATE TABLE app_private.session_mac_key (
    id boolean PRIMARY KEY DEFAULT true,
    key bytea NOT NULL,
    CONSTRAINT session_mac_key_singleton CHECK (id),
    CONSTRAINT session_mac_key_length CHECK (octet_length(key) = 32)
);

REVOKE ALL ON TABLE app_private.session_mac_key FROM PUBLIC;

CREATE TABLE app_private.function_revision (
    signature text PRIMARY KEY,
    definition_hash text NOT NULL
);

REVOKE ALL ON TABLE app_private.function_revision FROM PUBLIC;

CREATE FUNCTION app_private.install_session_mac_key(p_key bytea) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
BEGIN
    IF octet_length(p_key) IS DISTINCT FROM 32 THEN
        RAISE EXCEPTION 'session_mac_key_invalid' USING ERRCODE = '23514';
    END IF;
    INSERT INTO app_private.session_mac_key AS stored (id, key)
    VALUES (true, p_key)
    ON CONFLICT (id) DO UPDATE
        SET key = EXCLUDED.key
        WHERE stored.key = EXCLUDED.key;
    IF NOT EXISTS (SELECT 1 FROM app_private.session_mac_key WHERE key = p_key) THEN
        RAISE EXCEPTION 'session_mac_key_already_set' USING ERRCODE = '23514';
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION app_private.install_session_mac_key(bytea) FROM PUBLIC;

ALTER TABLE public.sessions
    ADD COLUMN idle_seconds integer NOT NULL DEFAULT 1800;

ALTER TABLE public.sessions
    ADD CONSTRAINT sessions_idle_seconds_range CHECK (idle_seconds BETWEEN 1 AND 86400);

REVOKE ALL ON TABLE public.sessions FROM zoom_app;
GRANT SELECT (
    id, user_id, created_at, last_seen_at, absolute_expires_at, revoked_at, idle_seconds
) ON public.sessions TO zoom_app;

CREATE FUNCTION public.role_allows(p_role text, p_permission text) RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog
AS $$
    SELECT CASE p_role
        WHEN 'company_administrator' THEN p_permission IN (
            'view_company', 'manage_accounting', 'manage_accounts', 'read_ledger', 'write_journals'
        )
        WHEN 'accountant' THEN p_permission IN ('view_company', 'read_ledger', 'write_journals')
        WHEN 'viewer' THEN p_permission IN ('view_company', 'read_ledger')
        ELSE false
    END;
$$;

CREATE FUNCTION public.session_user_id(p_token_hash bytea) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_user uuid;
    v_seen timestamptz;
    v_idle integer;
    v_absolute timestamptz;
    v_revoked timestamptz;
    v_disabled boolean;
BEGIN
    IF octet_length(p_token_hash) IS DISTINCT FROM 32 THEN
        RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
    END IF;
    SELECT sessions.user_id, sessions.last_seen_at, sessions.idle_seconds,
           sessions.absolute_expires_at, sessions.revoked_at,
           users.disabled_at IS NOT NULL
    INTO v_user, v_seen, v_idle, v_absolute, v_revoked, v_disabled
    FROM public.sessions AS sessions
    JOIN public.users AS users ON users.id = sessions.user_id
    WHERE sessions.token_hash = p_token_hash;
    IF NOT FOUND
       OR v_revoked IS NOT NULL
       OR v_disabled
       OR v_absolute <= now()
       OR v_seen + make_interval(secs => v_idle) <= now()
    THEN
        RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
    END IF;
    IF v_seen <= now() - interval '60 seconds' THEN
        UPDATE public.sessions
        SET last_seen_at = now()
        WHERE token_hash = p_token_hash
          AND revoked_at IS NULL;
    END IF;
    RETURN v_user;
END;
$$;

CREATE FUNCTION public.require_vertical(
    p_user uuid,
    p_company uuid,
    p_all boolean,
    p_vertical uuid
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
BEGIN
    IF p_vertical IS NULL THEN
        IF NOT p_all THEN
            RAISE EXCEPTION 'vertical_required' USING ERRCODE = '23514';
        END IF;
        RETURN;
    END IF;
    IF NOT p_all AND NOT EXISTS (
        SELECT 1 FROM public.membership_verticals
        WHERE user_id = p_user AND company_id = p_company AND vertical_id = p_vertical
    ) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM public.business_verticals
        WHERE id = p_vertical AND company_id = p_company AND active
    ) THEN
        RAISE EXCEPTION 'vertical_unavailable' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION public.actor_for_company(
    p_token_hash bytea,
    p_company uuid,
    p_permission text
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_user uuid;
    v_role text;
BEGIN
    v_user := public.session_user_id(p_token_hash);
    SELECT role INTO v_role
    FROM public.company_memberships
    WHERE user_id = v_user AND company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF NOT public.role_allows(v_role, p_permission) THEN
        RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;
    RETURN v_user;
END;
$$;

CREATE FUNCTION public.actor_for_scope(
    p_token_hash bytea,
    p_company uuid,
    p_permission text,
    p_vertical uuid
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_user uuid;
    v_role text;
    v_all boolean;
BEGIN
    v_user := public.session_user_id(p_token_hash);
    SELECT role, all_verticals INTO v_role, v_all
    FROM public.company_memberships
    WHERE user_id = v_user AND company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF NOT public.role_allows(v_role, p_permission) THEN
        RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;
    PERFORM public.require_vertical(v_user, p_company, v_all, p_vertical);
    RETURN v_user;
END;
$$;

CREATE FUNCTION public.actor_for_row(
    p_token_hash bytea,
    p_company uuid,
    p_permission text,
    p_kind text,
    p_id uuid
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_user uuid;
    v_role text;
    v_all boolean;
    v_vertical uuid;
    v_found boolean := false;
BEGIN
    v_user := public.session_user_id(p_token_hash);
    SELECT role, all_verticals INTO v_role, v_all
    FROM public.company_memberships
    WHERE user_id = v_user AND company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF NOT public.role_allows(v_role, p_permission) THEN
        RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;
    CASE p_kind
        WHEN 'journal' THEN
            SELECT vertical_id INTO v_vertical FROM public.journals
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'quotation' THEN
            SELECT vertical_id INTO v_vertical FROM public.sales_quotations
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'invoice' THEN
            SELECT vertical_id INTO v_vertical FROM public.sales_invoices
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'receipt' THEN
            SELECT vertical_id INTO v_vertical FROM public.customer_receipts
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'bill' THEN
            SELECT vertical_id INTO v_vertical FROM public.supplier_bills
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'expense' THEN
            SELECT vertical_id INTO v_vertical FROM public.direct_expenses
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'payment' THEN
            SELECT vertical_id INTO v_vertical FROM public.supplier_payments
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'customer_correction' THEN
            SELECT vertical_id INTO v_vertical FROM public.customer_corrections
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'supplier_correction' THEN
            SELECT vertical_id INTO v_vertical FROM public.supplier_corrections
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'customer_refund' THEN
            SELECT vertical_id INTO v_vertical FROM public.customer_refunds
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        WHEN 'supplier_refund' THEN
            SELECT vertical_id INTO v_vertical FROM public.supplier_refunds
            WHERE id = p_id AND company_id = p_company;
            v_found := FOUND;
        ELSE
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END CASE;
    IF NOT v_found THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    PERFORM public.require_vertical(v_user, p_company, v_all, v_vertical);
    RETURN v_user;
END;
$$;

CREATE FUNCTION public.refund_source_vertical(
    p_company uuid,
    p_side text,
    p_applications jsonb
) RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    element jsonb;
    target uuid;
    v_vertical uuid;
BEGIN
    IF jsonb_typeof(p_applications) IS DISTINCT FROM 'array'
       OR jsonb_array_length(p_applications) < 1
    THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    element := p_applications -> 0;
    IF COALESCE(element->>'correction_id', '') <> '' THEN
        target := (element->>'correction_id')::uuid;
        IF p_side = 'customer' THEN
            SELECT vertical_id INTO v_vertical FROM public.customer_corrections
            WHERE id = target AND company_id = p_company;
        ELSE
            SELECT vertical_id INTO v_vertical FROM public.supplier_corrections
            WHERE id = target AND company_id = p_company;
        END IF;
    ELSIF p_side = 'customer' AND COALESCE(element->>'receipt_id', '') <> '' THEN
        target := (element->>'receipt_id')::uuid;
        SELECT vertical_id INTO v_vertical FROM public.customer_receipts
        WHERE id = target AND company_id = p_company;
    ELSIF p_side = 'supplier' AND COALESCE(element->>'payment_id', '') <> '' THEN
        target := (element->>'payment_id')::uuid;
        SELECT vertical_id INTO v_vertical FROM public.supplier_payments
        WHERE id = target AND company_id = p_company;
    ELSE
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    RETURN v_vertical;
END;
$$;

CREATE FUNCTION public.open_login_session(
    p_user uuid,
    p_token_hash bytea,
    p_mac bytea,
    p_idle integer,
    p_absolute integer
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_key bytea;
    v_message bytea;
    v_mac bytea;
BEGIN
    IF octet_length(p_token_hash) IS DISTINCT FROM 32
       OR octet_length(p_mac) IS DISTINCT FROM 32
       OR p_idle IS NULL
       OR p_absolute IS NULL
       OR p_idle < 1
       OR p_idle > 86400
       OR p_absolute < p_idle
       OR p_absolute > 604800
    THEN
        RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
    END IF;
    SELECT key INTO v_key FROM app_private.session_mac_key;
    IF v_key IS NULL THEN
        RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
    END IF;
    v_message := convert_to(
        p_user::text || ':' || encode(p_token_hash, 'hex') || ':' || p_idle::text || ':' || p_absolute::text,
        'UTF8'
    );
    v_mac := app_private.hmac(v_message, v_key, 'sha256');
    IF v_mac IS DISTINCT FROM p_mac THEN
        RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM public.users
        WHERE id = p_user AND disabled_at IS NULL
    ) THEN
        RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
    END IF;
    INSERT INTO public.sessions (user_id, token_hash, absolute_expires_at, idle_seconds)
    VALUES (
        p_user,
        p_token_hash,
        now() + make_interval(secs => p_absolute),
        p_idle
    );
    PERFORM public.ensure_platform_admin_access(p_user);
END;
$$;

CREATE FUNCTION public.resolve_login_session(p_token_hash bytea)
RETURNS TABLE (id uuid, username text, is_platform_admin boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_user uuid;
BEGIN
    v_user := public.session_user_id(p_token_hash);
    RETURN QUERY
    SELECT users.id, users.username, users.is_platform_admin
    FROM public.users AS users
    WHERE users.id = v_user;
END;
$$;

CREATE FUNCTION public.revoke_login_session(p_token_hash bytea) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_user uuid;
BEGIN
    UPDATE public.sessions
    SET revoked_at = COALESCE(revoked_at, now())
    WHERE token_hash = p_token_hash
    RETURNING user_id INTO v_user;
    RETURN v_user;
END;
$$;

CREATE FUNCTION public.session_mac_matches(p_mac bytea) RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
    SELECT p_mac = app_private.hmac(
        convert_to('zoom-accounting-session-mac-v1', 'UTF8'),
        key,
        'sha256'
    )
    FROM app_private.session_mac_key;
$$;

CREATE FUNCTION public.post_journal_as_session(
    p_company uuid, p_journal uuid, p_token_hash bytea, p_key text, p_version bigint
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'journal', p_journal);
    RETURN QUERY SELECT * FROM public.post_journal(p_company, p_journal, v_actor, p_key, p_version);
END $$;

CREATE FUNCTION public.reverse_journal_as_session(
    p_company uuid, p_journal uuid, p_token_hash bytea, p_key text, p_date date, p_reason text
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'journal', p_journal);
    RETURN QUERY SELECT * FROM public.reverse_journal(p_company, p_journal, v_actor, p_key, p_date, p_reason);
END $$;

CREATE FUNCTION public.issue_sales_quotation_as_session(
    p_company uuid, p_quotation uuid, p_token_hash bytea, p_key text, p_version bigint
) RETURNS TABLE (quotation_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'quotation', p_quotation);
    RETURN QUERY SELECT * FROM public.issue_sales_quotation(p_company, p_quotation, v_actor, p_key, p_version);
END $$;

CREATE FUNCTION public.issue_sales_invoice_as_session(
    p_company uuid, p_invoice uuid, p_token_hash bytea, p_key text, p_version bigint
) RETURNS TABLE (invoice_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'invoice', p_invoice);
    RETURN QUERY SELECT * FROM public.issue_sales_invoice(p_company, p_invoice, v_actor, p_key, p_version);
END $$;

CREATE FUNCTION public.convert_sales_quotation_as_session(
    p_company uuid, p_quotation uuid, p_token_hash bytea, p_key text, p_invoice_date date, p_due_date date, p_revenue uuid
) RETURNS TABLE (invoice_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'quotation', p_quotation);
    RETURN QUERY SELECT * FROM public.convert_sales_quotation(
        p_company, p_quotation, v_actor, p_key, p_invoice_date, p_due_date, p_revenue
    );
END $$;

CREATE FUNCTION public.post_customer_receipt_in_vertical_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_organization uuid, p_date date,
    p_cash_account uuid, p_amount numeric, p_reference text, p_description text,
    p_allocations jsonb, p_vertical uuid
) RETURNS TABLE (receipt_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_scope(p_token_hash, p_company, 'write_journals', p_vertical);
    RETURN QUERY SELECT * FROM public.post_customer_receipt_in_vertical(
        p_company, v_actor, p_key, p_organization, p_date, p_cash_account, p_amount,
        p_reference, p_description, p_allocations, p_vertical
    );
END $$;

CREATE FUNCTION public.allocate_customer_receipt_as_session(
    p_company uuid, p_receipt uuid, p_token_hash bytea, p_key text, p_date date, p_allocations jsonb
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'receipt', p_receipt);
    RETURN public.allocate_customer_receipt(p_company, p_receipt, v_actor, p_key, p_date, p_allocations);
END $$;

CREATE FUNCTION public.reverse_customer_receipt_as_session(
    p_company uuid, p_receipt uuid, p_token_hash bytea, p_key text, p_date date, p_reason text
) RETURNS TABLE (receipt_id uuid, journal_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'receipt', p_receipt);
    RETURN QUERY SELECT * FROM public.reverse_customer_receipt(p_company, p_receipt, v_actor, p_key, p_date, p_reason);
END $$;

CREATE FUNCTION public.post_supplier_bill_as_session(
    p_company uuid, p_bill uuid, p_token_hash bytea, p_key text, p_version bigint
) RETURNS TABLE (bill_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'bill', p_bill);
    RETURN QUERY SELECT * FROM public.post_supplier_bill(p_company, p_bill, v_actor, p_key, p_version);
END $$;

CREATE FUNCTION public.post_direct_expense_as_session(
    p_company uuid, p_expense uuid, p_token_hash bytea, p_key text, p_version bigint
) RETURNS TABLE (expense_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'expense', p_expense);
    RETURN QUERY SELECT * FROM public.post_direct_expense(p_company, p_expense, v_actor, p_key, p_version);
END $$;

CREATE FUNCTION public.post_supplier_payment_in_vertical_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_organization uuid, p_date date,
    p_cash_account uuid, p_amount numeric, p_reference text, p_description text, p_role text,
    p_allocations jsonb, p_vertical uuid
) RETURNS TABLE (payment_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_scope(p_token_hash, p_company, 'write_journals', p_vertical);
    RETURN QUERY SELECT * FROM public.post_supplier_payment_in_vertical(
        p_company, v_actor, p_key, p_organization, p_date, p_cash_account, p_amount,
        p_reference, p_description, p_role, p_allocations, p_vertical
    );
END $$;

CREATE FUNCTION public.allocate_supplier_payment_as_session(
    p_company uuid, p_payment uuid, p_token_hash bytea, p_key text, p_date date, p_allocations jsonb
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'payment', p_payment);
    RETURN public.allocate_supplier_payment(p_company, p_payment, v_actor, p_key, p_date, p_allocations);
END $$;

CREATE FUNCTION public.reverse_supplier_payment_as_session(
    p_company uuid, p_payment uuid, p_token_hash bytea, p_key text, p_date date, p_reason text
) RETURNS TABLE (payment_id uuid, journal_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'payment', p_payment);
    RETURN QUERY SELECT * FROM public.reverse_supplier_payment(p_company, p_payment, v_actor, p_key, p_date, p_reason);
END $$;

CREATE FUNCTION public.post_party_opening_in_vertical_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_organization uuid, p_kind text,
    p_date date, p_due date, p_amount numeric, p_reference text, p_description text, p_vertical uuid
) RETURNS TABLE (opening_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_scope(p_token_hash, p_company, 'write_journals', p_vertical);
    RETURN QUERY SELECT * FROM public.post_party_opening_in_vertical(
        p_company, v_actor, p_key, p_organization, p_kind, p_date, p_due, p_amount,
        p_reference, p_description, p_vertical
    );
END $$;

CREATE FUNCTION public.post_opening_balance_in_vertical_as_session(
    p_company uuid, p_token_hash bytea, p_account uuid, p_date date,
    p_debit numeric, p_credit numeric, p_key text, p_vertical uuid
) RETURNS TABLE (journal_id uuid, posted_number bigint, journal_state text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_scope(p_token_hash, p_company, 'manage_accounting', p_vertical);
    RETURN QUERY SELECT * FROM public.post_opening_balance_in_vertical(
        p_company, v_actor, p_account, p_date, p_debit, p_credit, p_key, p_vertical
    );
END $$;

CREATE FUNCTION public.post_customer_correction_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_invoice uuid, p_kind text,
    p_date date, p_reference text, p_description text, p_lines jsonb
) RETURNS TABLE (correction_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'invoice', p_invoice);
    RETURN QUERY SELECT * FROM public.post_customer_correction(
        p_company, v_actor, p_key, p_invoice, p_kind, p_date, p_reference, p_description, p_lines
    );
END $$;

CREATE FUNCTION public.post_supplier_correction_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_bill uuid, p_kind text,
    p_date date, p_reference text, p_description text, p_lines jsonb
) RETURNS TABLE (correction_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'bill', p_bill);
    RETURN QUERY SELECT * FROM public.post_supplier_correction(
        p_company, v_actor, p_key, p_bill, p_kind, p_date, p_reference, p_description, p_lines
    );
END $$;

CREATE FUNCTION public.allocate_customer_credit_as_session(
    p_company uuid, p_correction uuid, p_token_hash bytea, p_key text, p_date date, p_allocations jsonb
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'customer_correction', p_correction);
    RETURN public.allocate_customer_credit(p_company, p_correction, v_actor, p_key, p_date, p_allocations);
END $$;

CREATE FUNCTION public.allocate_supplier_credit_as_session(
    p_company uuid, p_correction uuid, p_token_hash bytea, p_key text, p_date date, p_allocations jsonb
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'supplier_correction', p_correction);
    RETURN public.allocate_supplier_credit(p_company, p_correction, v_actor, p_key, p_date, p_allocations);
END $$;

CREATE FUNCTION public.reverse_customer_correction_as_session(
    p_company uuid, p_correction uuid, p_token_hash bytea, p_key text, p_date date, p_reason text
) RETURNS TABLE (correction_id uuid, journal_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'customer_correction', p_correction);
    RETURN QUERY SELECT * FROM public.reverse_customer_correction(p_company, p_correction, v_actor, p_key, p_date, p_reason);
END $$;

CREATE FUNCTION public.reverse_supplier_correction_as_session(
    p_company uuid, p_correction uuid, p_token_hash bytea, p_key text, p_date date, p_reason text
) RETURNS TABLE (correction_id uuid, journal_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'supplier_correction', p_correction);
    RETURN QUERY SELECT * FROM public.reverse_supplier_correction(p_company, p_correction, v_actor, p_key, p_date, p_reason);
END $$;

CREATE FUNCTION public.post_customer_refund_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_organization uuid, p_date date,
    p_cash_account uuid, p_reference text, p_description text, p_applications jsonb
) RETURNS TABLE (refund_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid; v_vertical uuid;
BEGIN
    v_vertical := public.refund_source_vertical(p_company, 'customer', p_applications);
    v_actor := public.actor_for_scope(p_token_hash, p_company, 'write_journals', v_vertical);
    RETURN QUERY SELECT * FROM public.post_customer_refund(
        p_company, v_actor, p_key, p_organization, p_date, p_cash_account, p_reference, p_description, p_applications
    );
END $$;

CREATE FUNCTION public.post_supplier_refund_as_session(
    p_company uuid, p_token_hash bytea, p_key text, p_organization uuid, p_date date,
    p_cash_account uuid, p_reference text, p_description text, p_applications jsonb
) RETURNS TABLE (refund_id uuid, journal_id uuid, document_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid; v_vertical uuid;
BEGIN
    v_vertical := public.refund_source_vertical(p_company, 'supplier', p_applications);
    v_actor := public.actor_for_scope(p_token_hash, p_company, 'write_journals', v_vertical);
    RETURN QUERY SELECT * FROM public.post_supplier_refund(
        p_company, v_actor, p_key, p_organization, p_date, p_cash_account, p_reference, p_description, p_applications
    );
END $$;

CREATE FUNCTION public.reverse_customer_refund_as_session(
    p_company uuid, p_refund uuid, p_token_hash bytea, p_key text, p_date date, p_reason text
) RETURNS TABLE (refund_id uuid, journal_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'customer_refund', p_refund);
    RETURN QUERY SELECT * FROM public.reverse_customer_refund(p_company, p_refund, v_actor, p_key, p_date, p_reason);
END $$;

CREATE FUNCTION public.reverse_supplier_refund_as_session(
    p_company uuid, p_refund uuid, p_token_hash bytea, p_key text, p_date date, p_reason text
) RETURNS TABLE (refund_id uuid, journal_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'supplier_refund', p_refund);
    RETURN QUERY SELECT * FROM public.reverse_supplier_refund(p_company, p_refund, v_actor, p_key, p_date, p_reason);
END $$;

CREATE FUNCTION public.apply_customer_receipt_as_session(
    p_company uuid, p_receipt uuid, p_token_hash bytea, p_key text, p_date date, p_correction uuid, p_amount numeric
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'receipt', p_receipt);
    RETURN public.apply_customer_receipt(p_company, p_receipt, v_actor, p_key, p_date, p_correction, p_amount);
END $$;

CREATE FUNCTION public.apply_supplier_payment_as_session(
    p_company uuid, p_payment uuid, p_token_hash bytea, p_key text, p_date date, p_correction uuid, p_amount numeric
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_row(p_token_hash, p_company, 'write_journals', 'payment', p_payment);
    RETURN public.apply_supplier_payment(p_company, p_payment, v_actor, p_key, p_date, p_correction, p_amount);
END $$;

CREATE FUNCTION public.initialize_reference_series_as_session(
    p_company uuid, p_token_hash bytea, p_vertical uuid, p_group boolean, p_type text, p_next bigint, p_reason text
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    IF COALESCE(p_group, false) THEN
        v_actor := public.actor_for_scope(p_token_hash, p_company, 'manage_accounting', NULL);
    ELSE
        v_actor := public.actor_for_scope(p_token_hash, p_company, 'manage_accounting', p_vertical);
    END IF;
    PERFORM public.initialize_reference_series(p_company, v_actor, p_vertical, p_group, p_type, p_next, p_reason);
END $$;

CREATE FUNCTION public.sync_legacy_document_sequence_as_session(
    p_company uuid, p_token_hash bytea, p_kind text, p_prefix text, p_next bigint
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.actor_for_company(p_token_hash, p_company, 'manage_accounting');
    PERFORM public.sync_legacy_document_sequence(p_company, v_actor, p_kind, p_prefix, p_next);
END $$;

CREATE FUNCTION public.allocate_party_reference_as_session(
    p_company uuid, p_token_hash bytea, p_organization uuid, p_vertical uuid, p_group boolean
) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    IF COALESCE(p_group, false) THEN
        v_actor := public.actor_for_scope(p_token_hash, p_company, 'write_journals', NULL);
    ELSE
        v_actor := public.actor_for_scope(p_token_hash, p_company, 'write_journals', p_vertical);
    END IF;
    RETURN public.allocate_party_reference(p_company, p_organization, p_vertical, p_group);
END $$;

CREATE FUNCTION public.allocate_contact_reference_as_session(
    p_company uuid, p_token_hash bytea, p_contact uuid, p_vertical uuid, p_group boolean
) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    IF COALESCE(p_group, false) THEN
        v_actor := public.actor_for_scope(p_token_hash, p_company, 'manage_accounting', NULL);
    ELSE
        v_actor := public.actor_for_scope(p_token_hash, p_company, 'manage_accounting', p_vertical);
    END IF;
    RETURN public.allocate_contact_reference(p_company, p_contact, p_vertical, p_group);
END $$;

CREATE FUNCTION public.admin_create_user_as_session(p_token_hash bytea, p_username text, p_password_hash text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    RETURN public.admin_create_user(v_actor, p_username, p_password_hash);
END $$;

CREATE FUNCTION public.admin_create_group_as_session(p_token_hash bytea, p_name text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    RETURN public.admin_create_group(v_actor, p_name);
END $$;

CREATE FUNCTION public.admin_link_company_as_session(p_token_hash bytea, p_company uuid, p_group uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    PERFORM public.admin_link_company(v_actor, p_company, p_group);
END $$;

CREATE FUNCTION public.admin_set_group_administrator_as_session(
    p_token_hash bytea, p_group uuid, p_user uuid, p_enabled boolean
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    PERFORM public.admin_set_group_administrator(v_actor, p_group, p_user, p_enabled);
END $$;

CREATE FUNCTION public.admin_create_company_as_session(p_token_hash bytea, p_name text, p_group uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    RETURN public.admin_create_company(v_actor, p_name, p_group);
END $$;

CREATE FUNCTION public.admin_save_vertical_as_session(
    p_token_hash bytea, p_company uuid, p_vertical uuid, p_code text, p_name text, p_active boolean
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    RETURN public.admin_save_vertical(v_actor, p_company, p_vertical, p_code, p_name, p_active);
END $$;

CREATE FUNCTION public.admin_set_membership_as_session(
    p_token_hash bytea, p_target uuid, p_company uuid, p_role text, p_all boolean, p_verticals uuid[]
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    PERFORM public.admin_set_membership(v_actor, p_target, p_company, p_role, p_all, p_verticals);
END $$;

CREATE FUNCTION public.admin_revoke_membership_as_session(p_token_hash bytea, p_target uuid, p_company uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    PERFORM public.admin_revoke_membership(v_actor, p_target, p_company);
END $$;

CREATE FUNCTION public.company_admin_authority_as_session(p_token_hash bytea, p_company uuid)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE v_actor uuid;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    RETURN public.company_admin_authority(v_actor, p_company);
END $$;

CREATE FUNCTION public.privileged_definitions_match() RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
    SELECT COALESCE(bool_and(
        p.oid IS NOT NULL
        AND md5(pg_get_functiondef(p.oid)) = revision.definition_hash
    ), false)
    FROM app_private.function_revision AS revision
    LEFT JOIN pg_namespace AS n ON n.nspname = split_part(revision.signature, '.', 1)
    LEFT JOIN pg_proc AS p
        ON p.pronamespace = n.oid
       AND n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')'
           = revision.signature;
$$;

REVOKE ALL ON FUNCTION
    public.role_allows(text, text),
    public.session_user_id(bytea),
    public.require_vertical(uuid, uuid, boolean, uuid),
    public.actor_for_company(bytea, uuid, text),
    public.actor_for_scope(bytea, uuid, text, uuid),
    public.actor_for_row(bytea, uuid, text, text, uuid),
    public.refund_source_vertical(uuid, text, jsonb),
    public.open_login_session(uuid, bytea, bytea, integer, integer),
    public.resolve_login_session(bytea),
    public.revoke_login_session(bytea),
    public.session_mac_matches(bytea),
    public.privileged_definitions_match()
FROM PUBLIC;

GRANT EXECUTE ON FUNCTION
    public.open_login_session(uuid, bytea, bytea, integer, integer),
    public.resolve_login_session(bytea),
    public.revoke_login_session(bytea),
    public.session_mac_matches(bytea),
    public.privileged_definitions_match()
TO zoom_app;

-- The generated entry points are granted below, after their privileges are cleared.
DO $$
DECLARE
    fn regprocedure;
BEGIN
    FOR fn IN
        SELECT p.oid::regprocedure
        FROM pg_proc AS p
        JOIN pg_namespace AS n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname LIKE '%\_as_session' ESCAPE '\'
    LOOP
        EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', fn);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO zoom_app', fn);
    END LOOP;
END $$;

REVOKE ALL ON FUNCTION
    public.post_journal(uuid, uuid, uuid, text, bigint),
    public.reverse_journal(uuid, uuid, uuid, text, date, text),
    public.issue_sales_quotation(uuid, uuid, uuid, text, bigint),
    public.issue_sales_invoice(uuid, uuid, uuid, text, bigint),
    public.convert_sales_quotation(uuid, uuid, uuid, text, date, date, uuid),
    public.post_customer_receipt(uuid, uuid, text, uuid, date, uuid, numeric, text, text, jsonb),
    public.post_customer_receipt_in_vertical(uuid, uuid, text, uuid, date, uuid, numeric, text, text, jsonb, uuid),
    public.allocate_customer_receipt(uuid, uuid, uuid, text, date, jsonb),
    public.reverse_customer_receipt(uuid, uuid, uuid, text, date, text),
    public.post_supplier_bill(uuid, uuid, uuid, text, bigint),
    public.post_direct_expense(uuid, uuid, uuid, text, bigint),
    public.post_supplier_payment(uuid, uuid, text, uuid, date, uuid, numeric, text, text, text, jsonb),
    public.post_supplier_payment_in_vertical(uuid, uuid, text, uuid, date, uuid, numeric, text, text, text, jsonb, uuid),
    public.allocate_supplier_payment(uuid, uuid, uuid, text, date, jsonb),
    public.reverse_supplier_payment(uuid, uuid, uuid, text, date, text),
    public.post_party_opening(uuid, uuid, text, uuid, text, date, date, numeric, text, text),
    public.post_party_opening_in_vertical(uuid, uuid, text, uuid, text, date, date, numeric, text, text, uuid),
    public.post_opening_balance(uuid, uuid, uuid, date, numeric, numeric, text),
    public.post_opening_balance_in_vertical(uuid, uuid, uuid, date, numeric, numeric, text, uuid),
    public.post_customer_correction(uuid, uuid, text, uuid, text, date, text, text, jsonb),
    public.post_supplier_correction(uuid, uuid, text, uuid, text, date, text, text, jsonb),
    public.allocate_customer_credit(uuid, uuid, uuid, text, date, jsonb),
    public.allocate_supplier_credit(uuid, uuid, uuid, text, date, jsonb),
    public.reverse_customer_correction(uuid, uuid, uuid, text, date, text),
    public.reverse_supplier_correction(uuid, uuid, uuid, text, date, text),
    public.post_customer_refund(uuid, uuid, text, uuid, date, uuid, text, text, jsonb),
    public.post_supplier_refund(uuid, uuid, text, uuid, date, uuid, text, text, jsonb),
    public.reverse_customer_refund(uuid, uuid, uuid, text, date, text),
    public.reverse_supplier_refund(uuid, uuid, uuid, text, date, text),
    public.apply_customer_receipt(uuid, uuid, uuid, text, date, uuid, numeric),
    public.apply_supplier_payment(uuid, uuid, uuid, text, date, uuid, numeric),
    public.allocate_document_number(uuid, text),
    public.initialize_reference_series(uuid, uuid, uuid, boolean, text, bigint, text),
    public.sync_legacy_document_sequence(uuid, uuid, text, text, bigint),
    public.allocate_party_reference(uuid, uuid, uuid, boolean),
    public.allocate_contact_reference(uuid, uuid, uuid, boolean),
    public.ensure_platform_admin_access(uuid),
    public.company_admin_authority(uuid, uuid),
    public.admin_set_membership(uuid, uuid, uuid, text, boolean, uuid[]),
    public.admin_revoke_membership(uuid, uuid, uuid),
    public.admin_save_vertical(uuid, uuid, uuid, text, text, boolean),
    public.admin_create_group(uuid, text),
    public.admin_link_company(uuid, uuid, uuid),
    public.admin_set_group_administrator(uuid, uuid, uuid, boolean),
    public.admin_create_company(uuid, text, uuid),
    public.admin_create_user(uuid, text, text)
FROM PUBLIC, zoom_app;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND (
      p.proname LIKE '%\_as_session' ESCAPE '\'
      OR p.proname IN (
          'open_login_session', 'resolve_login_session', 'revoke_login_session',
          'session_mac_matches', 'privileged_definitions_match'
      )
  );

CREATE INDEX journals_company_posted_date_idx
    ON public.journals (company_id, accounting_date, id)
    WHERE state = 'posted';
