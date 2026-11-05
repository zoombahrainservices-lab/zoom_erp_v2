-- Draft creation can be retried with the same key.
-- The posting functions already replay a stored key. This migration adds the
-- missing create actions and a session-checked registration function.
-- A matching key and fingerprint returns the original document.
-- A matching key with a different fingerprint raises idempotency_conflict.
-- This does not change posted journals or issued references.

ALTER TABLE public.purchase_idempotency_keys
    DROP CONSTRAINT purchase_idempotency_action_check;

ALTER TABLE public.purchase_idempotency_keys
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
            'allocate_opening'
        )
    );

CREATE FUNCTION public.store_purchase_idempotency_as_session(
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
    IF p_action NOT IN ('create_bill', 'create_expense')
       OR p_key IS NULL
       OR p_key !~ '^[A-Za-z0-9_-]{8,80}$'
       OR p_fingerprint IS NULL
       OR char_length(p_fingerprint) < 16
    THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    IF p_action = 'create_bill' THEN
        SELECT vertical_id INTO v_vertical
        FROM public.supplier_bills
        WHERE id = p_document AND company_id = p_company;
    ELSE
        SELECT vertical_id INTO v_vertical
        FROM public.direct_expenses
        WHERE id = p_document AND company_id = p_company;
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    PERFORM public.actor_for_scope(p_token_hash, p_company, 'write_journals', v_vertical);
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':' || p_action || ':' || p_key, 42));
    SELECT document_id, request_fingerprint
    INTO v_existing, v_fingerprint
    FROM public.purchase_idempotency_keys
    WHERE company_id = p_company AND action = p_action AND idempotency_key = p_key;
    IF FOUND THEN
        IF v_fingerprint IS DISTINCT FROM p_fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        RETURN v_existing;
    END IF;
    INSERT INTO public.purchase_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, p_action, p_key, p_fingerprint, p_document);
    RETURN p_document;
END;
$$;

REVOKE ALL ON FUNCTION public.store_purchase_idempotency_as_session(uuid, bytea, text, text, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.store_purchase_idempotency_as_session(uuid, bytea, text, text, text, uuid) TO zoom_app;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'store_purchase_idempotency_as_session';
