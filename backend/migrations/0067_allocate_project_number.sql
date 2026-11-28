-- The application role cannot call allocate_document_number. Project creation
-- allocates an OPS number through this function, in the same transaction as
-- the new project, after the login session has already been checked.

CREATE FUNCTION allocate_project_number(
    p_company uuid,
    p_vertical uuid,
    p_group boolean
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    PERFORM reference_context(
        CASE WHEN COALESCE(p_group, false) THEN NULL ELSE p_vertical END,
        CURRENT_DATE,
        COALESCE(p_group, false),
        NULL
    );
    RETURN allocate_document_number(p_company, 'future_operation');
END;
$$;

REVOKE ALL ON FUNCTION allocate_project_number(uuid, uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION allocate_project_number(uuid, uuid, boolean) TO zoom_app;
