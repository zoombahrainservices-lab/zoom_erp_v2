-- The application role could call note_session_assurance and mark a password
-- session remote, and it could rewrite authenticator rows directly.
-- Remote assurance now requires a one-time grant written only after the
-- database itself accepts an authenticator or recovery code.
-- Migration 0028 is unchanged.

CREATE TABLE app_private.remote_login_grant (
    user_id uuid PRIMARY KEY,
    granted_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON TABLE app_private.remote_login_grant FROM PUBLIC;

CREATE FUNCTION app_private.totp_matches(p_secret bytea, p_code text, p_at bigint)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v_entered integer;
    v_shift integer;
    v_at bigint;
    v_counter bigint;
    v_mac bytea;
    v_off integer;
    v_bin bigint;
BEGIN
    IF p_secret IS NULL
       OR octet_length(p_secret) <> 20
       OR p_code IS NULL
       OR p_code !~ '^[0-9]{6}$'
       OR p_at IS NULL
    THEN
        RETURN false;
    END IF;
    v_entered := p_code::integer;
    FOR v_shift IN -1..1 LOOP
        v_at := p_at + v_shift * 30;
        IF v_at < 0 THEN
            CONTINUE;
        END IF;
        v_counter := v_at / 30;
        v_mac := app_private.hmac(
            decode(lpad(to_hex(v_counter), 16, '0'), 'hex'),
            p_secret,
            'sha256'
        );
        v_off := get_byte(v_mac, 31) & 15;
        v_bin := ((get_byte(v_mac, v_off)::bigint & 127) << 24)
            + (get_byte(v_mac, v_off + 1)::bigint << 16)
            + (get_byte(v_mac, v_off + 2)::bigint << 8)
            + get_byte(v_mac, v_off + 3)::bigint;
        IF (v_bin % 1000000)::integer = v_entered THEN
            RETURN true;
        END IF;
    END LOOP;
    RETURN false;
END;
$$;

REVOKE ALL ON FUNCTION app_private.totp_matches(bytea, text, bigint) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.note_session_assurance(p_token_hash bytea, p_assurance text)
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
    IF p_assurance = 'remote' THEN
        DELETE FROM app_private.remote_login_grant AS grant_row
        WHERE grant_row.user_id = public.session_user_id(p_token_hash)
          AND grant_row.granted_at > pg_catalog.now() - pg_catalog.interval '2 minutes';
        IF NOT FOUND THEN
            RAISE EXCEPTION 'mfa_proof_required' USING ERRCODE = '28000';
        END IF;
    END IF;
    INSERT INTO public.session_assurance (token_hash, assurance)
    VALUES (p_token_hash, p_assurance)
    ON CONFLICT (token_hash) DO UPDATE
        SET assurance = EXCLUDED.assurance
    WHERE public.session_assurance.assurance = 'local'
      AND EXCLUDED.assurance = 'remote';
END;
$$;

CREATE FUNCTION public.mfa_enrollment_state(p_user uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_state text;
BEGIN
    SELECT CASE WHEN confirmed_at IS NOT NULL THEN 'confirmed' ELSE 'pending' END
    INTO v_state
    FROM public.user_mfa
    WHERE user_id = p_user;
    RETURN COALESCE(v_state, 'none');
END;
$$;

CREATE FUNCTION public.mfa_recent_challenge_count(p_user uuid)
RETURNS bigint
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
    SELECT COUNT(*)::bigint
    FROM public.mfa_challenges
    WHERE user_id = p_user
      AND created_at > pg_catalog.now() - pg_catalog.interval '15 minutes';
$$;

CREATE FUNCTION public.open_mfa_challenge(p_user uuid, p_token_hash bytea)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
BEGIN
    IF octet_length(p_token_hash) IS DISTINCT FROM 32
       OR NOT EXISTS (
           SELECT 1 FROM public.users
           WHERE id = p_user AND disabled_at IS NULL
       )
    THEN
        RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
    END IF;
    DELETE FROM public.mfa_challenges
    WHERE user_id = p_user AND expires_at <= pg_catalog.now();
    INSERT INTO public.mfa_challenges (token_hash, user_id, expires_at)
    VALUES (p_token_hash, p_user, pg_catalog.now() + pg_catalog.interval '5 minutes');
END;
$$;

CREATE FUNCTION public.save_unconfirmed_mfa(p_token_hash bytea, p_secret bytea)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_actor uuid;
    v_saved uuid;
BEGIN
    IF octet_length(p_secret) IS DISTINCT FROM 20 THEN
        RAISE EXCEPTION 'mfa_code_rejected' USING ERRCODE = '28000';
    END IF;
    v_actor := public.session_user_id(p_token_hash);
    INSERT INTO public.user_mfa (user_id, secret)
    VALUES (v_actor, p_secret)
    ON CONFLICT (user_id) DO UPDATE
        SET secret = EXCLUDED.secret,
            confirmed_at = NULL,
            created_at = pg_catalog.now()
        WHERE public.user_mfa.confirmed_at IS NULL
    RETURNING user_id INTO v_saved;
    RETURN v_saved IS NOT NULL;
END;
$$;

CREATE FUNCTION public.confirm_mfa_enrollment(
    p_token_hash bytea,
    p_code text,
    p_recovery_hashes bytea[]
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_actor uuid;
    v_secret bytea;
    v_now bigint;
    v_hash bytea;
BEGIN
    v_actor := public.session_user_id(p_token_hash);
    SELECT secret INTO v_secret
    FROM public.user_mfa
    WHERE user_id = v_actor AND confirmed_at IS NULL
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mfa_not_pending' USING ERRCODE = 'P0001';
    END IF;
    v_now := floor(extract(epoch FROM pg_catalog.clock_timestamp()))::bigint;
    IF NOT app_private.totp_matches(v_secret, p_code, v_now) THEN
        RAISE EXCEPTION 'mfa_code_rejected' USING ERRCODE = '28000';
    END IF;
    IF p_recovery_hashes IS NULL OR cardinality(p_recovery_hashes) <> 8 THEN
        RAISE EXCEPTION 'mfa_code_rejected' USING ERRCODE = '28000';
    END IF;
    DELETE FROM public.user_mfa_recovery WHERE user_id = v_actor;
    FOREACH v_hash IN ARRAY p_recovery_hashes LOOP
        IF octet_length(v_hash) IS DISTINCT FROM 32 THEN
            RAISE EXCEPTION 'mfa_code_rejected' USING ERRCODE = '28000';
        END IF;
        INSERT INTO public.user_mfa_recovery (user_id, code_hash)
        VALUES (v_actor, v_hash);
    END LOOP;
    UPDATE public.user_mfa
    SET confirmed_at = pg_catalog.now()
    WHERE user_id = v_actor;
END;
$$;

CREATE FUNCTION public.record_mfa_code(p_challenge_hash bytea, p_code text)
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
    INSERT INTO app_private.remote_login_grant (user_id)
    VALUES (v_user)
    ON CONFLICT (user_id) DO UPDATE
        SET granted_at = pg_catalog.now();
    outcome := 'ok';
    RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION
    public.mfa_enrollment_state(uuid),
    public.mfa_recent_challenge_count(uuid),
    public.open_mfa_challenge(uuid, bytea),
    public.save_unconfirmed_mfa(bytea, bytea),
    public.confirm_mfa_enrollment(bytea, text, bytea[]),
    public.record_mfa_code(bytea, text)
FROM PUBLIC;

GRANT EXECUTE ON FUNCTION
    public.mfa_enrollment_state(uuid),
    public.mfa_recent_challenge_count(uuid),
    public.open_mfa_challenge(uuid, bytea),
    public.save_unconfirmed_mfa(bytea, bytea),
    public.confirm_mfa_enrollment(bytea, text, bytea[]),
    public.record_mfa_code(bytea, text)
TO zoom_app;

REVOKE ALL ON TABLE public.user_mfa, public.user_mfa_recovery, public.mfa_challenges FROM zoom_app;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
      'note_session_assurance',
      'mfa_enrollment_state',
      'mfa_recent_challenge_count',
      'open_mfa_challenge',
      'save_unconfirmed_mfa',
      'confirm_mfa_enrollment',
      'record_mfa_code'
  )
ON CONFLICT (signature) DO UPDATE
    SET definition_hash = EXCLUDED.definition_hash;
