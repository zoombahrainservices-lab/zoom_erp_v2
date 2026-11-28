-- One Party ID per organization.
--
-- The approved party format is the existing group series:
--   ZGC-PTY-{YEAR}-{NUMBER}
-- The counter is the workspace group PTY series. The year is not part of the key.
-- Companies that share a business group share that series, so the visible ID
-- cannot be issued twice. A company with no business group is its own workspace.
--
-- An organization that already has a party reference keeps that text.
-- When several references exist, the group reference is the Party ID.
-- Otherwise the earliest reference is. No stored reference text is rewritten.
-- Organizations with no reference are not numbered by this migration.
-- backfill_party_references is the reviewed allocator. It is not called here.
-- Its year is organizations.created_at in Asia/Bahrain, which has been stored
-- since the party row was created. A missing creation timestamp is rejected
-- instead of being replaced with today's year.

ALTER TABLE party_references
    ADD COLUMN canonical boolean NOT NULL DEFAULT false;

WITH chosen AS (
    SELECT DISTINCT ON (organization_id) id
    FROM party_references
    ORDER BY organization_id, group_context DESC, created_at, id
)
UPDATE party_references
SET canonical = true
FROM chosen
WHERE party_references.id = chosen.id;

CREATE UNIQUE INDEX party_references_one_id
    ON party_references (organization_id)
    WHERE canonical;

CREATE UNIQUE INDEX party_references_company_text_key
    ON party_references (company_id, reference_text);

UPDATE reference_document_types
SET allocation_event = 'Successful creation. One party keeps this group Party ID for customer, supplier, and every vertical. An existing reference is not replaced.'
WHERE legacy_kind = 'party';

ALTER TABLE reference_series_audit
    DROP CONSTRAINT reference_series_audit_action_check;

ALTER TABLE reference_series_audit
    ADD CONSTRAINT reference_series_audit_action_check CHECK (
        action IN ('initialize', 'advance', 'allocate', 'backfill')
    );

CREATE FUNCTION party_name_key(p_value text) RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT lower(regexp_replace(btrim(COALESCE(p_value, '')), '\s+', ' ', 'g'));
$$;

CREATE FUNCTION party_phone_key(p_value text) RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT NULLIF(regexp_replace(COALESCE(p_value, ''), '[^0-9]', '', 'g'), '');
$$;

CREATE FUNCTION party_email_key(p_value text) RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT NULLIF(lower(btrim(COALESCE(p_value, ''))), '');
$$;

CREATE FUNCTION party_tax_key(p_value text) RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT NULLIF(lower(regexp_replace(btrim(COALESCE(p_value, '')), '\s+', '', 'g')), '');
$$;

CREATE FUNCTION allocate_party_reference_dated(
    p_company uuid,
    p_organization uuid,
    p_date date
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    existing text;
    assigned text;
    v_year integer;
    v_number bigint;
    promoted uuid;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM organizations WHERE id = p_organization AND company_id = p_company
    ) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;

    SELECT reference_text INTO existing
    FROM party_references
    WHERE organization_id = p_organization AND canonical
    FOR UPDATE;
    IF existing IS NOT NULL THEN
        RETURN existing;
    END IF;

    SELECT id, reference_text INTO promoted, existing
    FROM party_references
    WHERE organization_id = p_organization
    ORDER BY group_context DESC, created_at, id
    LIMIT 1
    FOR UPDATE;
    IF existing IS NOT NULL THEN
        UPDATE party_references SET canonical = true WHERE id = promoted;
        RETURN existing;
    END IF;

    -- Parties are company masters. The visible ID is the group series,
    -- shared by every company in the workspace. A vertical does not take another number.
    PERFORM reference_context(NULL, p_date, true, p_organization);
    assigned := allocate_document_number(p_company, 'party');
    SELECT reference_year, series_number INTO v_year, v_number
    FROM reference_allocations
    WHERE source_table = 'organizations' AND source_id = p_organization;
    INSERT INTO party_references (
        company_id, organization_id, vertical_id, group_context, canonical,
        reference_text, series_number, reference_year
    ) VALUES (
        p_company, p_organization, NULL, true, true, assigned, v_number, v_year
    );
    RETURN assigned;
END;
$$;

CREATE OR REPLACE FUNCTION allocate_party_reference(
    p_company uuid,
    p_organization uuid,
    p_vertical uuid,
    p_group boolean
) RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    -- p_vertical and p_group remain for the session permission check.
    -- They do not choose a second series.
    RETURN allocate_party_reference_dated(p_company, p_organization, NULL);
END;
$$;

ALTER TABLE sales_idempotency_keys
    DROP CONSTRAINT sales_idempotency_action_check;

ALTER TABLE sales_idempotency_keys
    ADD CONSTRAINT sales_idempotency_action_check CHECK (
        action IN (
            'create_quotation',
            'create_invoice',
            'issue_quotation',
            'convert_quotation',
            'issue_invoice',
            'post_receipt',
            'allocate_receipt',
            'reverse_receipt',
            'create_party'
        )
    );

CREATE FUNCTION reserve_party_creation_as_session(
    p_company uuid,
    p_token_hash bytea,
    p_key text,
    p_fingerprint text,
    p_vertical uuid,
    p_group boolean
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_existing uuid;
    v_fingerprint text;
BEGIN
    IF p_key IS NULL
       OR p_key !~ '^[A-Za-z0-9_-]{8,80}$'
       OR p_fingerprint IS NULL
       OR char_length(p_fingerprint) < 16
    THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    IF COALESCE(p_group, false) THEN
        PERFORM public.actor_for_scope(p_token_hash, p_company, 'write_journals', NULL);
    ELSE
        PERFORM public.actor_for_scope(p_token_hash, p_company, 'write_journals', p_vertical);
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':create_party:' || p_key, 42));
    SELECT document_id, request_fingerprint
    INTO v_existing, v_fingerprint
    FROM public.sales_idempotency_keys
    WHERE company_id = p_company AND action = 'create_party' AND idempotency_key = p_key;
    IF FOUND THEN
        IF v_fingerprint IS DISTINCT FROM p_fingerprint THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM public.organizations
            WHERE id = v_existing AND company_id = p_company
        ) THEN
            RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
        END IF;
        RETURN v_existing;
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION store_party_creation_as_session(
    p_company uuid,
    p_token_hash bytea,
    p_key text,
    p_fingerprint text,
    p_organization uuid,
    p_vertical uuid,
    p_group boolean
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_existing uuid;
    v_fingerprint text;
BEGIN
    IF p_key IS NULL
       OR p_key !~ '^[A-Za-z0-9_-]{8,80}$'
       OR p_fingerprint IS NULL
       OR char_length(p_fingerprint) < 16
    THEN
        RAISE EXCEPTION 'invalid_idempotency_key' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM public.organizations
        WHERE id = p_organization AND company_id = p_company
    ) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF COALESCE(p_group, false) THEN
        PERFORM public.actor_for_scope(p_token_hash, p_company, 'write_journals', NULL);
    ELSE
        PERFORM public.actor_for_scope(p_token_hash, p_company, 'write_journals', p_vertical);
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(p_company::text || ':create_party:' || p_key, 42));
    SELECT document_id, request_fingerprint
    INTO v_existing, v_fingerprint
    FROM public.sales_idempotency_keys
    WHERE company_id = p_company AND action = 'create_party' AND idempotency_key = p_key;
    IF FOUND THEN
        IF v_fingerprint IS DISTINCT FROM p_fingerprint OR v_existing IS DISTINCT FROM p_organization THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE = '23514';
        END IF;
        RETURN v_existing;
    END IF;
    INSERT INTO public.sales_idempotency_keys (
        company_id, action, idempotency_key, request_fingerprint, document_id
    ) VALUES (p_company, 'create_party', p_key, p_fingerprint, p_organization);
    RETURN p_organization;
END;
$$;

CREATE FUNCTION preview_party_reference_backfill(p_company uuid)
RETURNS TABLE (
    organization_id uuid,
    party_name text,
    created_at timestamptz,
    reference_date date,
    reference_year integer,
    party_id text
)
LANGUAGE sql
STABLE
AS $$
    SELECT organizations.id,
           organizations.name,
           organizations.created_at,
           (organizations.created_at AT TIME ZONE settings.business_timezone)::date,
           EXTRACT(YEAR FROM (organizations.created_at AT TIME ZONE settings.business_timezone))::integer,
           party_ref.reference_text
    FROM organizations
    CROSS JOIN reference_settings AS settings
    LEFT JOIN party_references AS party_ref
      ON party_ref.organization_id = organizations.id
     AND party_ref.canonical
    WHERE organizations.company_id = p_company
    ORDER BY organizations.created_at, organizations.id;
$$;

CREATE FUNCTION backfill_party_references(p_company uuid, p_actor uuid) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    rec record;
    assigned text;
    v_date date;
    v_number bigint;
    v_count integer := 0;
    v_timezone text;
BEGIN
    IF p_company IS NULL OR NOT EXISTS (SELECT 1 FROM companies WHERE id = p_company) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    IF p_actor IS NULL OR NOT EXISTS (SELECT 1 FROM users WHERE id = p_actor) THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('party-create:' || p_company::text, 42));
    SELECT business_timezone INTO v_timezone FROM reference_settings;
    IF NOT EXISTS (
        SELECT 1 FROM reference_series
        WHERE workspace_id = reference_workspace(p_company)
          AND vertical_code = ''
          AND document_type = 'PTY'
    ) THEN
        PERFORM initialize_reference_series(
            p_company, p_actor, NULL, true, 'PTY', 1,
            'Backfill of parties that had no Party ID.'
        );
    END IF;
    FOR rec IN
        SELECT organizations.id, organizations.created_at
        FROM organizations
        WHERE organizations.company_id = p_company
          AND NOT EXISTS (
              SELECT 1 FROM party_references
              WHERE party_references.organization_id = organizations.id
                AND party_references.canonical
          )
        ORDER BY organizations.created_at, organizations.id
        FOR UPDATE
    LOOP
        v_date := (rec.created_at AT TIME ZONE v_timezone)::date;
        IF v_date IS NULL THEN
            RAISE EXCEPTION 'party_reference_date_unavailable' USING ERRCODE = '23514';
        END IF;
        assigned := allocate_party_reference_dated(p_company, rec.id, v_date);
        SELECT series_number INTO v_number
        FROM party_references
        WHERE organization_id = rec.id AND canonical;
        INSERT INTO reference_series_audit (
            workspace_id, vertical_code, document_type, action,
            series_number, reference_text, reason, actor_user_id, company_id
        ) VALUES (
            reference_workspace(p_company), '', 'PTY', 'backfill',
            v_number, assigned,
            'Backfill using the party creation date in Asia/Bahrain. The counter was not reset.',
            p_actor, p_company
        );
        INSERT INTO security_audit_events (
            event_type, outcome, actor_user_id, company_id, detail
        ) VALUES (
            'party_reference_backfill', 'success', p_actor, p_company, left(assigned, 200)
        );
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION allocate_party_reference_dated(uuid, uuid, date) FROM PUBLIC, zoom_app;
REVOKE ALL ON FUNCTION preview_party_reference_backfill(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION preview_party_reference_backfill(uuid) TO zoom_app;
REVOKE ALL ON FUNCTION backfill_party_references(uuid, uuid) FROM PUBLIC, zoom_app;
REVOKE ALL ON FUNCTION reserve_party_creation_as_session(uuid, bytea, text, text, uuid, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION store_party_creation_as_session(uuid, bytea, text, text, uuid, uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION reserve_party_creation_as_session(uuid, bytea, text, text, uuid, boolean) TO zoom_app;
GRANT EXECUTE ON FUNCTION store_party_creation_as_session(uuid, bytea, text, text, uuid, uuid, boolean) TO zoom_app;

INSERT INTO app_private.function_revision (signature, definition_hash)
SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
       md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
      'allocate_party_reference_dated',
      'backfill_party_references',
      'reserve_party_creation_as_session',
      'store_party_creation_as_session'
  );
