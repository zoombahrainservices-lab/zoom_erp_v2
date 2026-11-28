-- Business results are reporting views. They do not create journals,
-- companies, or verticals, and they do not change a posted document.
-- Office Rent and Warehouse Rent stay separate from each other and from
-- expense categories of similar names. NEX and BIC are parties. TCP is a job.
-- A linked vertical is a reference only. It does not grant access and it
-- does not attribute every document in that vertical.

CREATE TABLE business_activities (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    name text NOT NULL,
    linked_vertical_id uuid,
    archived_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT business_activities_company_key UNIQUE (company_id, id),
    CONSTRAINT business_activities_vertical_fkey
        FOREIGN KEY (company_id, linked_vertical_id)
        REFERENCES business_verticals (company_id, id),
    CONSTRAINT business_activities_code_check CHECK (
        code = btrim(code) AND char_length(code) BETWEEN 1 AND 40
    ),
    CONSTRAINT business_activities_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 80
    )
);

CREATE UNIQUE INDEX business_activities_code_key
    ON business_activities (company_id, lower(code));
CREATE UNIQUE INDEX business_activities_name_key
    ON business_activities (company_id, lower(name));

CREATE TABLE reporting_groups (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    kind text NOT NULL,
    name text NOT NULL,
    activity_id uuid,
    organization_id uuid,
    job_id uuid,
    sort_order integer NOT NULL DEFAULT 0,
    archived_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT reporting_groups_company_key UNIQUE (company_id, id),
    CONSTRAINT reporting_groups_kind_check CHECK (
        kind IN ('activity', 'external_company', 'project')
    ),
    CONSTRAINT reporting_groups_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 80
    ),
    CONSTRAINT reporting_groups_target_check CHECK (
        (kind = 'activity' AND activity_id IS NOT NULL AND organization_id IS NULL AND job_id IS NULL)
        OR (kind = 'external_company' AND activity_id IS NULL AND job_id IS NULL)
        OR (kind = 'project' AND activity_id IS NULL AND organization_id IS NULL)
    ),
    CONSTRAINT reporting_groups_activity_fkey
        FOREIGN KEY (company_id, activity_id) REFERENCES business_activities (company_id, id),
    CONSTRAINT reporting_groups_organization_fkey
        FOREIGN KEY (company_id, organization_id) REFERENCES organizations (company_id, id),
    CONSTRAINT reporting_groups_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id)
);

CREATE UNIQUE INDEX reporting_groups_activity_key
    ON reporting_groups (company_id, activity_id)
    WHERE activity_id IS NOT NULL AND archived_at IS NULL;
CREATE UNIQUE INDEX reporting_groups_name_key
    ON reporting_groups (company_id, kind, lower(name))
    WHERE archived_at IS NULL;

CREATE TABLE classification_reviews (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    group_id uuid NOT NULL,
    status text NOT NULL,
    detail text NOT NULL,
    candidate_ids uuid[] NOT NULL DEFAULT '{}',
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT classification_reviews_group_key UNIQUE (group_id),
    CONSTRAINT classification_reviews_group_fkey
        FOREIGN KEY (company_id, group_id) REFERENCES reporting_groups (company_id, id) ON DELETE CASCADE,
    CONSTRAINT classification_reviews_status_check CHECK (status IN ('missing', 'ambiguous')),
    CONSTRAINT classification_reviews_detail_check CHECK (char_length(detail) <= 400)
);

-- Line shares. A released row stays for history. The active shares of one
-- line, within one dimension, cannot exceed 100. Party, job, and activity
-- shares are separate and are not added together.
CREATE TABLE activity_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    activity_id uuid NOT NULL,
    source_kind text NOT NULL,
    source_line_id uuid NOT NULL,
    document_id uuid NOT NULL,
    percent numeric NOT NULL,
    origin text NOT NULL DEFAULT 'manual',
    note text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    released_at timestamptz,
    released_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT activity_allocations_activity_fkey
        FOREIGN KEY (company_id, activity_id) REFERENCES business_activities (company_id, id),
    CONSTRAINT activity_allocations_kind_check CHECK (
        source_kind IN (
            'invoice_line', 'bill_line', 'expense_line',
            'customer_correction_line', 'supplier_correction_line', 'journal_line'
        )
    ),
    CONSTRAINT activity_allocations_percent_check CHECK (
        percent > 0 AND percent <= 100 AND scale(percent) <= 4
    ),
    CONSTRAINT activity_allocations_origin_check CHECK (origin IN ('manual', 'import')),
    CONSTRAINT activity_allocations_note_check CHECK (char_length(note) <= 200),
    CONSTRAINT activity_allocations_release_check CHECK (
        (released_at IS NULL AND released_by IS NULL) OR released_at IS NOT NULL
    )
);

CREATE UNIQUE INDEX activity_allocations_active_key
    ON activity_allocations (source_kind, source_line_id, activity_id)
    WHERE released_at IS NULL;
CREATE INDEX activity_allocations_document_idx
    ON activity_allocations (company_id, document_id);

CREATE TABLE customer_attributions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    source_kind text NOT NULL,
    source_line_id uuid NOT NULL,
    document_id uuid NOT NULL,
    percent numeric NOT NULL,
    origin text NOT NULL DEFAULT 'manual',
    note text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    released_at timestamptz,
    released_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT customer_attributions_party_fkey
        FOREIGN KEY (company_id, organization_id) REFERENCES organizations (company_id, id),
    CONSTRAINT customer_attributions_kind_check CHECK (
        source_kind IN (
            'invoice_line', 'bill_line', 'expense_line',
            'customer_correction_line', 'supplier_correction_line', 'journal_line'
        )
    ),
    CONSTRAINT customer_attributions_percent_check CHECK (
        percent > 0 AND percent <= 100 AND scale(percent) <= 4
    ),
    CONSTRAINT customer_attributions_origin_check CHECK (origin IN ('manual', 'import')),
    CONSTRAINT customer_attributions_note_check CHECK (char_length(note) <= 200),
    CONSTRAINT customer_attributions_release_check CHECK (
        (released_at IS NULL AND released_by IS NULL) OR released_at IS NOT NULL
    )
);

CREATE UNIQUE INDEX customer_attributions_active_key
    ON customer_attributions (source_kind, source_line_id, organization_id)
    WHERE released_at IS NULL;
CREATE INDEX customer_attributions_document_idx
    ON customer_attributions (company_id, document_id);

CREATE FUNCTION activity_allocations_total_check() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.released_at IS NULL AND (
        SELECT COALESCE(SUM(percent), 0) FROM activity_allocations
        WHERE source_kind = NEW.source_kind
          AND source_line_id = NEW.source_line_id
          AND released_at IS NULL
    ) > 100 THEN
        RAISE EXCEPTION 'allocation_over_line' USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER activity_allocations_total_check
AFTER INSERT OR UPDATE ON activity_allocations
FOR EACH ROW
EXECUTE FUNCTION activity_allocations_total_check();

CREATE FUNCTION customer_attributions_total_check() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.released_at IS NULL AND (
        SELECT COALESCE(SUM(percent), 0) FROM customer_attributions
        WHERE source_kind = NEW.source_kind
          AND source_line_id = NEW.source_line_id
          AND released_at IS NULL
    ) > 100 THEN
        RAISE EXCEPTION 'allocation_over_line' USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER customer_attributions_total_check
AFTER INSERT OR UPDATE ON customer_attributions
FOR EACH ROW
EXECUTE FUNCTION customer_attributions_total_check();

CREATE FUNCTION activity_allocations_release_only() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.activity_id IS DISTINCT FROM OLD.activity_id
       OR NEW.source_kind IS DISTINCT FROM OLD.source_kind
       OR NEW.source_line_id IS DISTINCT FROM OLD.source_line_id
       OR NEW.document_id IS DISTINCT FROM OLD.document_id
       OR NEW.percent IS DISTINCT FROM OLD.percent
       OR NEW.origin IS DISTINCT FROM OLD.origin
       OR NEW.note IS DISTINCT FROM OLD.note
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR OLD.released_at IS NOT NULL THEN
        RAISE EXCEPTION 'allocation_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION customer_attributions_release_only() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
       OR NEW.source_kind IS DISTINCT FROM OLD.source_kind
       OR NEW.source_line_id IS DISTINCT FROM OLD.source_line_id
       OR NEW.document_id IS DISTINCT FROM OLD.document_id
       OR NEW.percent IS DISTINCT FROM OLD.percent
       OR NEW.origin IS DISTINCT FROM OLD.origin
       OR NEW.note IS DISTINCT FROM OLD.note
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR OLD.released_at IS NOT NULL THEN
        RAISE EXCEPTION 'allocation_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER activity_allocations_release_only
BEFORE UPDATE ON activity_allocations
FOR EACH ROW
EXECUTE FUNCTION activity_allocations_release_only();

CREATE TRIGGER customer_attributions_release_only
BEFORE UPDATE ON customer_attributions
FOR EACH ROW
EXECUTE FUNCTION customer_attributions_release_only();

ALTER TABLE sales_invoices ADD COLUMN activity_id uuid;
ALTER TABLE sales_invoices
    ADD CONSTRAINT sales_invoices_activity_fkey
        FOREIGN KEY (company_id, activity_id) REFERENCES business_activities (company_id, id);

ALTER TABLE sales_quotations ADD COLUMN activity_id uuid;
ALTER TABLE sales_quotations
    ADD CONSTRAINT sales_quotations_activity_fkey
        FOREIGN KEY (company_id, activity_id) REFERENCES business_activities (company_id, id);

ALTER TABLE supplier_bills
    ADD COLUMN activity_id uuid,
    ADD COLUMN customer_organization_id uuid;
ALTER TABLE supplier_bills
    ADD CONSTRAINT supplier_bills_activity_fkey
        FOREIGN KEY (company_id, activity_id) REFERENCES business_activities (company_id, id),
    ADD CONSTRAINT supplier_bills_customer_attribution_fkey
        FOREIGN KEY (company_id, customer_organization_id) REFERENCES organizations (company_id, id);

ALTER TABLE direct_expenses ADD COLUMN activity_id uuid;
ALTER TABLE direct_expenses
    ADD CONSTRAINT direct_expenses_activity_fkey
        FOREIGN KEY (company_id, activity_id) REFERENCES business_activities (company_id, id);

CREATE FUNCTION lock_activity_after_draft() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.state <> 'draft' AND NEW.activity_id IS DISTINCT FROM OLD.activity_id THEN
        RAISE EXCEPTION 'classification_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_invoices_lock_activity
BEFORE UPDATE ON sales_invoices
FOR EACH ROW
EXECUTE FUNCTION lock_activity_after_draft();

CREATE TRIGGER sales_quotations_lock_activity
BEFORE UPDATE ON sales_quotations
FOR EACH ROW
EXECUTE FUNCTION lock_activity_after_draft();

CREATE FUNCTION lock_bill_classification_after_draft() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.state <> 'draft' AND (
        NEW.activity_id IS DISTINCT FROM OLD.activity_id
        OR NEW.customer_organization_id IS DISTINCT FROM OLD.customer_organization_id
    ) THEN
        RAISE EXCEPTION 'classification_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_bills_lock_classification
BEFORE UPDATE ON supplier_bills
FOR EACH ROW
EXECUTE FUNCTION lock_bill_classification_after_draft();

CREATE FUNCTION lock_expense_classification_after_draft() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.state <> 'draft' AND (
        NEW.activity_id IS DISTINCT FROM OLD.activity_id
        OR NEW.customer_organization_id IS DISTINCT FROM OLD.customer_organization_id
    ) THEN
        RAISE EXCEPTION 'classification_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER direct_expenses_lock_classification
BEFORE UPDATE ON direct_expenses
FOR EACH ROW
EXECUTE FUNCTION lock_expense_classification_after_draft();

-- Exact party and job matches only. A partial name is not a match.
-- More than one match is recorded and left unset. An existing link is kept.
CREATE FUNCTION business_party_matches(p_company uuid, p_token text)
RETURNS TABLE (id uuid)
LANGUAGE sql
STABLE
AS $$
    SELECT DISTINCT organizations.id
    FROM organizations
    LEFT JOIN party_references
        ON party_references.organization_id = organizations.id
       AND party_references.company_id = organizations.company_id
       AND party_references.canonical
    WHERE organizations.company_id = p_company
      AND (
          lower(regexp_replace(btrim(organizations.name), '\s+', ' ', 'g')) = lower(p_token)
          OR upper(btrim(COALESCE(party_references.reference_text, ''))) = upper(p_token)
      );
$$;

CREATE FUNCTION business_job_matches(p_company uuid, p_token text)
RETURNS TABLE (id uuid)
LANGUAGE sql
STABLE
AS $$
    SELECT jobs.id
    FROM jobs
    WHERE jobs.company_id = p_company
      AND (
          lower(btrim(jobs.code)) = lower(p_token)
          OR lower(regexp_replace(btrim(jobs.name), '\s+', ' ', 'g')) = lower(p_token)
      );
$$;

CREATE FUNCTION link_business_result_matches(p_company uuid) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    group_row reporting_groups%ROWTYPE;
    match_count integer;
    only_id uuid;
    candidates uuid[];
BEGIN
    UPDATE business_activities AS activity
    SET linked_vertical_id = vertical.id,
        updated_at = now()
    FROM business_verticals AS vertical
    WHERE activity.company_id = p_company
      AND vertical.company_id = activity.company_id
      AND activity.linked_vertical_id IS NULL
      AND activity.archived_at IS NULL
      AND (
          (activity.code = 'ADVERTISING' AND vertical.code = 'ADV')
          OR (activity.code = 'EVENTS' AND vertical.code = 'EVN')
          OR (activity.code = 'CONSULTANCY' AND vertical.code = 'BCN')
      )
      AND (
          SELECT COUNT(*) FROM business_verticals AS same
          WHERE same.company_id = activity.company_id AND same.code = vertical.code
      ) = 1;

    FOR group_row IN
        SELECT * FROM reporting_groups
        WHERE company_id = p_company AND archived_at IS NULL
          AND kind = 'external_company' AND organization_id IS NULL
    LOOP
        SELECT COUNT(*) INTO match_count
        FROM business_party_matches(p_company, group_row.name);
        SELECT COALESCE(array_agg(id), '{}') INTO candidates
        FROM business_party_matches(p_company, group_row.name);
        only_id := CASE WHEN match_count = 1 THEN candidates[1] ELSE NULL END;
        IF match_count = 1 THEN
            UPDATE reporting_groups
            SET organization_id = only_id, updated_at = now()
            WHERE id = group_row.id AND organization_id IS NULL;
            DELETE FROM classification_reviews WHERE group_id = group_row.id;
        ELSIF match_count = 0 THEN
            INSERT INTO classification_reviews (company_id, group_id, status, detail, candidate_ids)
            VALUES (
                p_company, group_row.id, 'missing',
                'No party is named exactly ' || group_row.name || '. Nothing was created.',
                '{}'
            )
            ON CONFLICT (group_id) DO UPDATE
            SET status = 'missing', detail = EXCLUDED.detail, candidate_ids = '{}', updated_at = now();
        ELSE
            INSERT INTO classification_reviews (company_id, group_id, status, detail, candidate_ids)
            VALUES (
                p_company, group_row.id, 'ambiguous',
                'More than one party matches ' || group_row.name || '. Choose the party. Nothing was merged.',
                candidates
            )
            ON CONFLICT (group_id) DO UPDATE
            SET status = 'ambiguous', detail = EXCLUDED.detail,
                candidate_ids = EXCLUDED.candidate_ids, updated_at = now();
        END IF;
    END LOOP;

    FOR group_row IN
        SELECT * FROM reporting_groups
        WHERE company_id = p_company AND archived_at IS NULL
          AND kind = 'project' AND job_id IS NULL
    LOOP
        SELECT COUNT(*) INTO match_count
        FROM business_job_matches(p_company, group_row.name);
        SELECT COALESCE(array_agg(id), '{}') INTO candidates
        FROM business_job_matches(p_company, group_row.name);
        only_id := CASE WHEN match_count = 1 THEN candidates[1] ELSE NULL END;
        IF match_count = 1 THEN
            UPDATE reporting_groups
            SET job_id = only_id, updated_at = now()
            WHERE id = group_row.id AND job_id IS NULL;
            DELETE FROM classification_reviews WHERE group_id = group_row.id;
        ELSIF match_count = 0 THEN
            INSERT INTO classification_reviews (company_id, group_id, status, detail, candidate_ids)
            VALUES (
                p_company, group_row.id, 'missing',
                'No job has the code or name ' || group_row.name || '. A job was not created.',
                '{}'
            )
            ON CONFLICT (group_id) DO UPDATE
            SET status = 'missing', detail = EXCLUDED.detail, candidate_ids = '{}', updated_at = now();
        ELSE
            INSERT INTO classification_reviews (company_id, group_id, status, detail, candidate_ids)
            VALUES (
                p_company, group_row.id, 'ambiguous',
                'More than one job matches ' || group_row.name || '. Choose the job.',
                candidates
            )
            ON CONFLICT (group_id) DO UPDATE
            SET status = 'ambiguous', detail = EXCLUDED.detail,
                candidate_ids = EXCLUDED.candidate_ids, updated_at = now();
        END IF;
    END LOOP;
END;
$$;

CREATE FUNCTION seed_business_results(p_company uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO business_activities (company_id, code, name)
    SELECT p_company, seed.code, seed.name
    FROM (VALUES
        ('OFFICE_RENT', 'Office Rent', 10),
        ('WAREHOUSE_RENT', 'Warehouse Rent', 20),
        ('ADVERTISING', 'Advertising', 30),
        ('EVENTS', 'Events', 40),
        ('MARTIAL_ARTS', 'Martial Arts', 50),
        ('CONSULTANCY', 'Consultancy', 60),
        ('ZOOM_IT', 'Zoom IT', 70)
    ) AS seed(code, name, sort_order)
    WHERE NOT EXISTS (
        SELECT 1 FROM business_activities existing
        WHERE existing.company_id = p_company AND lower(existing.code) = lower(seed.code)
    );

    INSERT INTO reporting_groups (company_id, kind, name, activity_id, sort_order)
    SELECT activity.company_id, 'activity', activity.name, activity.id, seed.sort_order
    FROM business_activities AS activity
    JOIN (VALUES
        ('OFFICE_RENT', 10),
        ('WAREHOUSE_RENT', 20),
        ('ADVERTISING', 30),
        ('EVENTS', 40),
        ('MARTIAL_ARTS', 50),
        ('CONSULTANCY', 60),
        ('ZOOM_IT', 70)
    ) AS seed(code, sort_order) ON lower(seed.code) = lower(activity.code)
    WHERE activity.company_id = p_company
      AND NOT EXISTS (
          SELECT 1 FROM reporting_groups existing
          WHERE existing.company_id = activity.company_id
            AND existing.activity_id = activity.id
            AND existing.archived_at IS NULL
      );

    INSERT INTO reporting_groups (company_id, kind, name, sort_order)
    SELECT p_company, seed.kind, seed.name, seed.sort_order
    FROM (VALUES
        ('external_company', 'NEX', 80),
        ('external_company', 'BIC', 90),
        ('project', 'TCP', 100)
    ) AS seed(kind, name, sort_order)
    WHERE NOT EXISTS (
        SELECT 1 FROM reporting_groups existing
        WHERE existing.company_id = p_company
          AND existing.kind = seed.kind
          AND lower(existing.name) = lower(seed.name)
          AND existing.archived_at IS NULL
    );

    PERFORM link_business_result_matches(p_company);
END;
$$;

CREATE FUNCTION seed_business_results_for_company() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM seed_business_results(NEW.id);
    RETURN NEW;
END;
$$;

CREATE TRIGGER companies_seed_business_results
AFTER INSERT ON companies
FOR EACH ROW
EXECUTE FUNCTION seed_business_results_for_company();

SELECT seed_business_results(id) FROM companies;

ALTER TABLE security_audit_events DROP CONSTRAINT security_audit_events_document_check;
ALTER TABLE security_audit_events ADD CONSTRAINT security_audit_events_document_check CHECK (
    (document_kind IS NULL) = (document_id IS NULL)
    AND (
        document_kind IS NULL OR document_kind IN (
            'sales_quotation', 'sales_invoice', 'customer_receipt', 'customer_credit',
            'customer_charge', 'customer_refund', 'supplier_bill', 'supplier_payment',
            'supplier_credit', 'supplier_charge', 'supplier_refund', 'direct_expense',
            'party_opening', 'bank_transfer', 'job',
            'asset', 'asset_document', 'asset_assignment', 'asset_maintenance',
            'asset_allocation', 'staff_member', 'company_obligation',
            'business_activity', 'reporting_group', 'activity_allocation', 'customer_attribution'
        )
    )
);

REVOKE ALL ON TABLE
    business_activities,
    reporting_groups,
    classification_reviews,
    activity_allocations,
    customer_attributions
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON
    business_activities,
    reporting_groups,
    classification_reviews,
    activity_allocations,
    customer_attributions
TO zoom_app;

REVOKE DELETE, TRUNCATE ON
    business_activities,
    reporting_groups,
    activity_allocations,
    customer_attributions
FROM zoom_app;

-- A resolved review is removed. The activity, group, and allocation rows stay.
REVOKE TRUNCATE ON classification_reviews FROM zoom_app;
GRANT DELETE ON classification_reviews TO zoom_app;

REVOKE ALL ON FUNCTION
    activity_allocations_total_check(),
    customer_attributions_total_check(),
    activity_allocations_release_only(),
    customer_attributions_release_only(),
    lock_activity_after_draft(),
    lock_bill_classification_after_draft(),
    lock_expense_classification_after_draft(),
    business_party_matches(uuid, text),
    business_job_matches(uuid, text),
    link_business_result_matches(uuid),
    seed_business_results(uuid),
    seed_business_results_for_company()
FROM PUBLIC;

GRANT EXECUTE ON FUNCTION
    business_party_matches(uuid, text),
    business_job_matches(uuid, text),
    link_business_result_matches(uuid)
TO zoom_app;
