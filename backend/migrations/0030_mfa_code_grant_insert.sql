-- record_mfa_code returns a column named user_id. PostgreSQL then treats
-- that name as a variable, so the grant insert in 0029 is ambiguous.
-- This replaces the function body. It does not change migration 0029.

CREATE OR REPLACE FUNCTION public.record_mfa_code(p_challenge_hash bytea, p_code text)
RETURNS TABLE (outcome text, user_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_user uuid;
    v_attempts integer;
    v_norm text;
    v_hash bytea;
    v_secret bytea;
    v_now bigint;
BEGIN
    outcome := 'rejected';
    user_id := NULL;
    IF octet_length(p_challenge_hash) IS DISTINCT FROM 32
       OR p_code IS NULL
       OR char_length(p_code) > 32
    THEN
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT challenges.user_id, challenges.attempts
    INTO v_user, v_attempts
    FROM public.mfa_challenges AS challenges
    WHERE challenges.token_hash = p_challenge_hash
      AND challenges.expires_at > pg_catalog.now()
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN NEXT;
        RETURN;
    END IF;
    user_id := v_user;
    IF EXISTS (
        SELECT 1 FROM public.users
        WHERE id = v_user AND disabled_at IS NOT NULL
    ) THEN
        RETURN NEXT;
        RETURN;
    END IF;
    IF v_attempts >= 5 THEN
        DELETE FROM public.mfa_challenges WHERE token_hash = p_challenge_hash;
        RETURN NEXT;
        RETURN;
    END IF;
    v_norm := upper(regexp_replace(p_code, '[ -]', '', 'g'));
    IF v_norm ~ '^[A-Z0-9]{8}$' THEN
        v_hash := app_private.digest(convert_to(v_norm, 'UTF8'), 'sha256');
        UPDATE public.user_mfa_recovery
        SET used_at = pg_catalog.now()
        WHERE user_mfa_recovery.user_id = v_user
          AND code_hash = v_hash
          AND used_at IS NULL;
        IF NOT FOUND THEN
            v_attempts := v_attempts + 1;
        ELSE
            v_attempts := NULL;
        END IF;
    ELSE
        SELECT secret INTO v_secret
        FROM public.user_mfa
        WHERE user_mfa.user_id = v_user AND confirmed_at IS NOT NULL;
        v_now := floor(extract(epoch FROM pg_catalog.clock_timestamp()))::bigint;
        IF v_secret IS NULL OR NOT app_private.totp_matches(v_secret, p_code, v_now) THEN
            v_attempts := v_attempts + 1;
        ELSE
            v_attempts := NULL;
        END IF;
    END IF;
    IF v_attempts IS NOT NULL THEN
        IF v_attempts >= 5 THEN
            DELETE FROM public.mfa_challenges WHERE token_hash = p_challenge_hash;
        ELSE
            UPDATE public.mfa_challenges
            SET attempts = v_attempts
            WHERE token_hash = p_challenge_hash;
        END IF;
        RETURN NEXT;
        RETURN;
    END IF;
    DELETE FROM public.mfa_challenges WHERE token_hash = p_challenge_hash;
    INSERT INTO app_private.remote_login_grant
    VALUES (v_user, pg_catalog.now())
    ON CONFLICT ON CONSTRAINT remote_login_grant_pkey
    DO UPDATE SET granted_at = pg_catalog.now();
    outcome := 'ok';
    RETURN NEXT;
END;
$$;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'record_mfa_code'
ON CONFLICT (signature) DO UPDATE
    SET definition_hash = EXCLUDED.definition_hash;
