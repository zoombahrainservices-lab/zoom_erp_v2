-- Party ID is ZGC-ORG-{NUMBER}, for example ZGC-ORG-000467.
-- The number is the existing group party counter. It does not contain a year
-- and it does not restart. An ID already stored is not rewritten.

UPDATE reference_document_types
SET code = 'ORG',
    allocation_event = 'Successful creation. One party keeps ZGC-ORG-{NUMBER} for customer, supplier, and every vertical. An existing reference is not replaced.'
WHERE legacy_kind = 'party' AND code = 'PTY';

UPDATE reference_series
SET document_type = 'ORG'
WHERE vertical_code = '' AND document_type = 'PTY';

CREATE OR REPLACE FUNCTION allocate_party_reference_dated(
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
    issued text;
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

    PERFORM reference_context(NULL, p_date, true, p_organization);
    issued := allocate_document_number(p_company, 'party');
    SELECT reference_year, series_number INTO v_year, v_number
    FROM reference_allocations
    WHERE source_table = 'organizations' AND source_id = p_organization;
    assigned := 'ZGC-ORG-' || reference_pad(v_number);
    UPDATE reference_allocations
    SET reference_text = assigned
    WHERE source_table = 'organizations' AND source_id = p_organization
      AND reference_text = issued;
    UPDATE reference_series
    SET last_allocated_reference = assigned
    WHERE workspace_id = reference_workspace(p_company)
      AND vertical_code = ''
      AND document_type = 'ORG'
      AND last_allocated_reference = issued;
    UPDATE reference_series_audit
    SET reference_text = assigned
    WHERE reference_text = issued
      AND document_type = 'ORG'
      AND series_number = v_number;
    INSERT INTO party_references (
        company_id, organization_id, vertical_id, group_context, canonical,
        reference_text, series_number, reference_year
    ) VALUES (
        p_company, p_organization, NULL, true, true, assigned, v_number, v_year
    );
    RETURN assigned;
END;
$$;

CREATE OR REPLACE FUNCTION backfill_party_references(p_company uuid, p_actor uuid) RETURNS integer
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
          AND document_type = 'ORG'
    ) THEN
        PERFORM initialize_reference_series(
            p_company, p_actor, NULL, true, 'ORG', 1,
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
            reference_workspace(p_company), '', 'ORG', 'backfill',
            v_number, assigned,
            'Backfill of Party IDs in creation order. The number does not include a year.',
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
REVOKE ALL ON FUNCTION backfill_party_references(uuid, uuid) FROM PUBLIC, zoom_app;

UPDATE app_private.function_revision AS revision
SET definition_hash = md5(pg_get_functiondef(p.oid))
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN ('allocate_party_reference_dated', 'backfill_party_references')
  AND revision.signature = n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')';
