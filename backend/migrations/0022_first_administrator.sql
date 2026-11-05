-- The application role can read users but cannot insert them. First-run setup
-- runs as that role, so the account, Zoom company, and official businesses are
-- created here with the migration owner's privileges. A second call is refused.

CREATE FUNCTION public.create_first_administrator(p_username text, p_password_hash text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
    v_user uuid;
    v_group uuid;
    v_company uuid;
BEGIN
    IF p_username IS NULL OR p_username !~ '^[a-z0-9._-]{1,64}$' THEN
        RAISE EXCEPTION 'invalid_username' USING ERRCODE = '23514';
    END IF;
    IF p_password_hash IS NULL
       OR p_password_hash NOT LIKE '$argon2id$%'
       OR char_length(p_password_hash) > 512
    THEN
        RAISE EXCEPTION 'invalid_password' USING ERRCODE = '23514';
    END IF;
    LOCK TABLE public.users IN EXCLUSIVE MODE;
    IF EXISTS (SELECT 1 FROM public.users) THEN
        RAISE EXCEPTION 'already_configured' USING ERRCODE = '23505';
    END IF;
    INSERT INTO public.users (username, password_hash, is_platform_admin)
    VALUES (p_username, p_password_hash, true)
    RETURNING id INTO v_user;
    INSERT INTO public.business_groups (name)
    VALUES ('Zoom Group of Companies')
    RETURNING id INTO v_group;
    INSERT INTO public.companies (name, business_group_id)
    VALUES ('Zoom Group of Companies', v_group)
    RETURNING id INTO v_company;
    INSERT INTO public.business_verticals (company_id, code, name)
    SELECT v_company, code, name
    FROM public.reference_vertical_codes
    WHERE NOT is_group
    ORDER BY code;
    INSERT INTO public.company_memberships (user_id, company_id, role, all_verticals)
    VALUES (v_user, v_company, 'company_administrator', true);
    INSERT INTO public.security_audit_events
        (event_type, outcome, target_user_id, company_id, username)
    VALUES ('user_created', 'success', v_user, v_company, p_username);
END;
$$;

REVOKE ALL ON FUNCTION public.create_first_administrator(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_first_administrator(text, text) TO zoom_app;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'create_first_administrator';

-- Called by company_admin_authority_as_session, whose search_path is pg_catalog.
-- Without its own search_path this function cannot see public.users and the
-- company list is reported as a database failure.
CREATE OR REPLACE FUNCTION public.company_admin_authority(p_actor uuid, p_company uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public
AS $$
DECLARE
    actor_platform boolean;
    member_role text;
    member_all boolean;
BEGIN
    SELECT is_platform_admin INTO actor_platform
    FROM public.users
    WHERE id = p_actor AND disabled_at IS NULL;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF actor_platform THEN
        RETURN 'platform';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM public.companies
        JOIN public.business_group_administrators admins
          ON admins.group_id = companies.business_group_id
        WHERE companies.id = p_company AND admins.user_id = p_actor
    ) THEN
        RETURN 'group';
    END IF;
    SELECT role, all_verticals INTO member_role, member_all
    FROM public.company_memberships
    WHERE user_id = p_actor AND company_id = p_company;
    IF member_role = 'company_administrator' THEN
        RETURN CASE WHEN member_all THEN 'company_all' ELSE 'company_selected' END;
    END IF;
    RETURN NULL;
END;
$$;

UPDATE app_private.function_revision AS revision
SET definition_hash = md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'company_admin_authority'
  AND revision.signature = n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')';
