-- A platform administrator receives every company as company administrator
-- with all verticals at sign-in. The runtime role cannot write memberships,
-- so this function does that write.

CREATE FUNCTION ensure_platform_admin_access(p_user uuid) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM users
        WHERE id = p_user AND is_platform_admin AND disabled_at IS NULL
    ) THEN
        RETURN;
    END IF;

    WITH granted AS (
        INSERT INTO company_memberships (user_id, company_id, role, all_verticals, granted_by)
        SELECT p_user, companies.id, 'company_administrator', true, p_user
        FROM companies
        ON CONFLICT (user_id, company_id) DO UPDATE
        SET role = EXCLUDED.role,
            all_verticals = EXCLUDED.all_verticals,
            granted_by = EXCLUDED.granted_by,
            updated_at = now()
        WHERE company_memberships.role IS DISTINCT FROM EXCLUDED.role
           OR company_memberships.all_verticals IS DISTINCT FROM EXCLUDED.all_verticals
        RETURNING company_id
    )
    INSERT INTO security_audit_events (
        event_type, outcome, actor_user_id, target_user_id, company_id, detail
    )
    SELECT
        'platform_company_access',
        'success',
        p_user,
        p_user,
        granted.company_id,
        'company administrator; verticals all'
    FROM granted;

    DELETE FROM membership_verticals WHERE user_id = p_user;
END;
$$;

REVOKE ALL ON FUNCTION ensure_platform_admin_access(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ensure_platform_admin_access(uuid) TO zoom_app;
