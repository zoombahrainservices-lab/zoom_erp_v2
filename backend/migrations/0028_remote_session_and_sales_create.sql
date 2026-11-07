-- A session opened without authenticator confirmation stays local.
-- Replaying that session through a remote gateway does not skip MFA.
-- Quotation and invoice drafts can be retried with the same key.
-- This does not post a journal and does not change an issued document.

CREATE TABLE public.session_assurance (
    token_hash bytea PRIMARY KEY REFERENCES public.sessions (token_hash) ON DELETE CASCADE,
    assurance text NOT NULL,
    CONSTRAINT session_assurance_check CHECK (assurance IN ('local', 'remote'))
);

REVOKE ALL ON TABLE public.session_assurance FROM PUBLIC;

CREATE FUNCTION public.note_session_assurance(p_token_hash bytea, p_assurance text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
BEGIN
    IF p_assurance NOT IN ('local', 'remote')
       OR public.session_user_id(p_token_hash) IS NULL
    THEN
        RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
    END IF;
    INSERT INTO public.session_assurance (token_hash, assurance)
    VALUES (p_token_hash, p_assurance)
    ON CONFLICT (token_hash) DO UPDATE
        SET assurance = EXCLUDED.assurance
        WHERE public.session_assurance.assurance = 'local'
          AND EXCLUDED.assurance = 'remote';
END;
$$;

CREATE FUNCTION public.session_assurance(p_token_hash bytea)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_assurance text;
BEGIN
    SELECT assurance INTO v_assurance
    FROM public.session_assurance
    WHERE token_hash = p_token_hash;
    RETURN COALESCE(v_assurance, 'local');
END;
$$;

REVOKE ALL ON FUNCTION public.note_session_assurance(bytea, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.session_assurance(bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.note_session_assurance(bytea, text) TO zoom_app;
GRANT EXECUTE ON FUNCTION public.session_assurance(bytea) TO zoom_app;

ALTER TABLE public.sales_idempotency_keys
    DROP CONSTRAINT sales_idempotency_action_check;

ALTER TABLE public.sales_idempotency_keys
    ADD CONSTRAINT sales_idempotency_action_check CHECK (
        action IN (
            'create_quotation',
            'create_invoice',
            'issue_quotation',
            'convert_quotation',
            'issue_invoice',
            'post_receipt',
            'allocate_receipt',
            'reverse_receipt'
        )
    );

CREATE FUNCTION public.reserve_sales_idempotency_as_session(
    p_company uuid,
    p_token_hash bytea,
    p_action text,
    p_key text,
    p_fingerprint text,
    p_vertical uuid
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_existing uuid;
    v_fingerprint text;
BEGIN
    IF p_action NOT IN ('create_quotation', 'create_invoice')
       OR p_key IS NULL
       OR p_key !~ '^[A-Za-z0-9_-]{8,80}$'
       OR p_fingerprint IS NULL
       OR char_length(p_fingerprint) < 16
    THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    PERFORM public.actor_for_scope(p_token_hash, p_company, 'write_journals', p_vertical);
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':' || p_action || ':' || p_key, 42));
    SELECT document_id, request_fingerprint
    INTO v_existing, v_fingerprint
    FROM public.sales_idempotency_keys
    WHERE company_id = p_company AND action = p_action AND idempotency_key = p_key;
    IF FOUND THEN
        IF v_fingerprint IS DISTINCT FROM p_fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        RETURN v_existing;
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION public.store_sales_idempotency_as_session(
    p_company uuid,
    p_token_hash bytea,
    p_action text,
    p_key text,
    p_fingerprint text,
    p_document uuid
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_vertical uuid;
    v_existing uuid;
    v_fingerprint text;
BEGIN
    IF p_action NOT IN ('create_quotation', 'create_invoice')
       OR p_key IS NULL
       OR p_key !~ '^[A-Za-z0-9_-]{8,80}$'
       OR p_fingerprint IS NULL
       OR char_length(p_fingerprint) < 16
    THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    IF p_action = 'create_quotation' THEN
        SELECT vertical_id INTO v_vertical
        FROM public.sales_quotations
        WHERE id = p_document AND company_id = p_company;
    ELSE
        SELECT vertical_id INTO v_vertical
        FROM public.sales_invoices
        WHERE id = p_document AND company_id = p_company;
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    PERFORM public.actor_for_scope(p_token_hash, p_company, 'write_journals', v_vertical);
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':' || p_action || ':' || p_key, 42));
    SELECT document_id, request_fingerprint
    INTO v_existing, v_fingerprint
    FROM public.sales_idempotency_keys
    WHERE company_id = p_company AND action = p_action AND idempotency_key = p_key;
    IF FOUND THEN
        IF v_fingerprint IS DISTINCT FROM p_fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        RETURN v_existing;
    END IF;
    INSERT INTO public.sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, p_action, p_key, p_fingerprint, p_document);
    RETURN p_document;
END;
$$;

REVOKE ALL ON FUNCTION public.reserve_sales_idempotency_as_session(uuid, bytea, text, text, text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.store_sales_idempotency_as_session(uuid, bytea, text, text, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reserve_sales_idempotency_as_session(uuid, bytea, text, text, text, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION public.store_sales_idempotency_as_session(uuid, bytea, text, text, text, uuid) TO zoom_app;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
      'note_session_assurance',
      'session_assurance',
      'reserve_sales_idempotency_as_session',
      'store_sales_idempotency_as_session'
  );
