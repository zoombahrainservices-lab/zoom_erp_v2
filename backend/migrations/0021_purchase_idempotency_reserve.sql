-- The application role cannot call purchase_take_idempotency directly.
-- Draft creation reserves its key through the login session, before inserting
-- the document, and still registers the key in the same transaction.

CREATE FUNCTION public.reserve_purchase_idempotency_as_session(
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
    IF p_action NOT IN ('create_bill', 'create_expense')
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
    FROM public.purchase_idempotency_keys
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

REVOKE ALL ON FUNCTION public.reserve_purchase_idempotency_as_session(uuid, bytea, text, text, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reserve_purchase_idempotency_as_session(uuid, bytea, text, text, text, uuid) TO zoom_app;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'reserve_purchase_idempotency_as_session';
