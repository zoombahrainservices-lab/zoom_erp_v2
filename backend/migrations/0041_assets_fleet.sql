-- Assets and fleet. This register tracks physical things. Creating or
-- changing a row does not post a journal, capitalize a purchase, or
-- calculate depreciation. Cost links are audited shares of posted bill
-- and expense lines. They do not change those documents or post again.

CREATE TABLE asset_categories (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    shared_use boolean NOT NULL DEFAULT false,
    active boolean NOT NULL DEFAULT true,
    UNIQUE (company_id, id),
    CONSTRAINT asset_categories_code_check CHECK (
        code = btrim(code) AND char_length(code) BETWEEN 1 AND 40
    ),
    CONSTRAINT asset_categories_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 120
    ),
    CONSTRAINT asset_categories_kind_check CHECK (
        kind IN (
            'vehicle', 'computer', 'furniture', 'tool', 'machinery', 'equipment', 'other'
        )
    )
);

CREATE UNIQUE INDEX asset_categories_code_key ON asset_categories (company_id, lower(code));

CREATE TABLE asset_company_settings (
    company_id uuid PRIMARY KEY REFERENCES companies (id) ON DELETE CASCADE,
    block_failed boolean NOT NULL DEFAULT false,
    block_expired boolean NOT NULL DEFAULT false,
    block_missing boolean NOT NULL DEFAULT false,
    reminder_offsets integer[] NOT NULL DEFAULT ARRAY[60, 30, 14, 7, 0, -1],
    escalation_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT asset_company_settings_offsets_check CHECK (
        cardinality(reminder_offsets) BETWEEN 1 AND 8
    )
);

CREATE TABLE assets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    vertical_id uuid,
    category_id uuid NOT NULL,
    reference text NOT NULL,
    name text NOT NULL,
    description text NOT NULL DEFAULT '',
    ownership_class text NOT NULL DEFAULT 'owned',
    manufacturer text NOT NULL DEFAULT '',
    model text NOT NULL DEFAULT '',
    serial_number text NOT NULL DEFAULT '',
    location text NOT NULL DEFAULT '',
    responsible_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    acquisition_date date,
    supplier_organization_id uuid REFERENCES organizations (id) ON DELETE SET NULL,
    purchase_bill_id uuid REFERENCES supplier_bills (id) ON DELETE SET NULL,
    purchase_line_id uuid REFERENCES supplier_bill_lines (id) ON DELETE SET NULL,
    warranty_until date,
    warranty_no_expiry boolean NOT NULL DEFAULT false,
    warranty_notes text NOT NULL DEFAULT '',
    status text NOT NULL DEFAULT 'available',
    version bigint NOT NULL DEFAULT 1,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT assets_category_fkey
        FOREIGN KEY (company_id, category_id) REFERENCES asset_categories (company_id, id),
    CONSTRAINT assets_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT assets_reference_check CHECK (
        reference = btrim(reference) AND char_length(reference) BETWEEN 1 AND 80
    ),
    CONSTRAINT assets_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 200
    ),
    CONSTRAINT assets_description_check CHECK (char_length(description) <= 4000),
    CONSTRAINT assets_ownership_check CHECK (
        ownership_class IN ('owned', 'leased', 'rented')
    ),
    CONSTRAINT assets_text_check CHECK (
        char_length(manufacturer) <= 120
        AND char_length(model) <= 120
        AND char_length(serial_number) <= 80
        AND char_length(location) <= 200
        AND char_length(warranty_notes) <= 2000
    ),
    CONSTRAINT assets_warranty_check CHECK (
        NOT warranty_no_expiry OR warranty_until IS NULL
    ),
    CONSTRAINT assets_status_check CHECK (
        status IN ('available', 'assigned', 'under_maintenance', 'retired', 'disposed')
    ),
    CONSTRAINT assets_version_check CHECK (version > 0)
);

CREATE UNIQUE INDEX assets_reference_key ON assets (company_id, lower(reference));
CREATE UNIQUE INDEX assets_serial_key ON assets (company_id, lower(serial_number))
    WHERE serial_number <> '';
CREATE INDEX assets_company_status_idx ON assets (company_id, status, lower(reference));
CREATE INDEX assets_vertical_idx ON assets (company_id, vertical_id);

CREATE FUNCTION assets_company_immutable() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id THEN
        RAISE EXCEPTION 'asset_company_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER assets_company_immutable
BEFORE UPDATE ON assets
FOR EACH ROW
EXECUTE FUNCTION assets_company_immutable();

CREATE TABLE asset_ownership_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    asset_id uuid NOT NULL,
    from_class text NOT NULL,
    to_class text NOT NULL,
    reason text NOT NULL,
    actor_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT asset_ownership_events_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id) ON DELETE CASCADE,
    CONSTRAINT asset_ownership_events_reason_check CHECK (
        char_length(btrim(reason)) BETWEEN 8 AND 400
    )
);

CREATE INDEX asset_ownership_events_asset_idx
    ON asset_ownership_events (company_id, asset_id, created_at);

CREATE TABLE asset_vehicles (
    asset_id uuid PRIMARY KEY,
    company_id uuid NOT NULL,
    plate_number text NOT NULL DEFAULT '',
    registration_category text NOT NULL DEFAULT '',
    chassis_vin text NOT NULL DEFAULT '',
    make text NOT NULL DEFAULT '',
    model text NOT NULL DEFAULT '',
    manufacture_year integer,
    manufacture_date date,
    fuel_type text NOT NULL DEFAULT '',
    odometer numeric NOT NULL DEFAULT 0,
    odometer_unit text NOT NULL DEFAULT 'km',
    lease_contract_reference text NOT NULL DEFAULT '',
    finance_contract_reference text NOT NULL DEFAULT '',
    CONSTRAINT asset_vehicles_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id) ON DELETE CASCADE,
    CONSTRAINT asset_vehicles_text_check CHECK (
        char_length(plate_number) <= 40
        AND char_length(registration_category) <= 80
        AND char_length(chassis_vin) <= 40
        AND char_length(make) <= 80
        AND char_length(model) <= 80
        AND char_length(fuel_type) <= 40
        AND char_length(lease_contract_reference) <= 80
        AND char_length(finance_contract_reference) <= 80
    ),
    CONSTRAINT asset_vehicles_year_check CHECK (
        manufacture_year IS NULL OR manufacture_year BETWEEN 1900 AND 2100
    ),
    CONSTRAINT asset_vehicles_odometer_check CHECK (
        odometer >= 0 AND scale(odometer) <= 3 AND odometer <= 999999999999.999
    ),
    CONSTRAINT asset_vehicles_unit_check CHECK (odometer_unit IN ('km', 'mi', 'hours'))
);

-- A plate is not the vehicle. The same plate may be reused. VIN and other
-- stored identifiers are compared without changing the text that was entered.
CREATE UNIQUE INDEX asset_vehicles_vin_key
    ON asset_vehicles (company_id, lower(btrim(chassis_vin)))
    WHERE btrim(chassis_vin) <> '';
CREATE INDEX asset_vehicles_plate_idx
    ON asset_vehicles (company_id, lower(plate_number))
    WHERE plate_number <> '';

CREATE TABLE asset_readings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    asset_id uuid NOT NULL,
    reading numeric NOT NULL,
    unit text NOT NULL,
    read_on date NOT NULL,
    source text NOT NULL,
    note text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT asset_readings_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id) ON DELETE CASCADE,
    CONSTRAINT asset_readings_value_check CHECK (
        reading >= 0 AND scale(reading) <= 3 AND reading <= 999999999999.999
    ),
    CONSTRAINT asset_readings_unit_check CHECK (unit IN ('km', 'mi', 'hours')),
    CONSTRAINT asset_readings_source_check CHECK (
        source IN ('manual', 'assignment', 'maintenance')
    ),
    CONSTRAINT asset_readings_note_check CHECK (char_length(note) <= 400)
);

CREATE INDEX asset_readings_asset_idx ON asset_readings (company_id, asset_id, read_on, created_at);

CREATE TABLE asset_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    asset_id uuid NOT NULL,
    assignee_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    assignee_contact_id uuid REFERENCES organization_contacts (id) ON DELETE SET NULL,
    job_id uuid,
    location text NOT NULL DEFAULT '',
    handed_over_at timestamptz NOT NULL,
    returned_at timestamptz,
    condition_out text NOT NULL DEFAULT '',
    condition_in text NOT NULL DEFAULT '',
    reading_out numeric,
    reading_in numeric,
    reading_unit text,
    notes text NOT NULL DEFAULT '',
    override_reason text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT asset_assignments_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id),
    CONSTRAINT asset_assignments_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id),
    CONSTRAINT asset_assignments_person_check CHECK (
        (assignee_user_id IS NOT NULL) <> (assignee_contact_id IS NOT NULL)
    ),
    CONSTRAINT asset_assignments_return_check CHECK (
        returned_at IS NULL OR returned_at >= handed_over_at
    ),
    CONSTRAINT asset_assignments_reading_check CHECK (
        (reading_out IS NULL OR (reading_out >= 0 AND scale(reading_out) <= 3))
        AND (reading_in IS NULL OR (reading_in >= 0 AND scale(reading_in) <= 3))
        AND (
            (reading_out IS NULL AND reading_in IS NULL AND reading_unit IS NULL)
            OR reading_unit IN ('km', 'mi', 'hours')
        )
    ),
    CONSTRAINT asset_assignments_text_check CHECK (
        char_length(location) <= 200
        AND char_length(condition_out) <= 400
        AND char_length(condition_in) <= 400
        AND char_length(notes) <= 2000
        AND (override_reason = '' OR char_length(btrim(override_reason)) BETWEEN 8 AND 400)
    )
);

CREATE INDEX asset_assignments_asset_idx
    ON asset_assignments (company_id, asset_id, handed_over_at);
CREATE INDEX asset_assignments_open_idx
    ON asset_assignments (company_id, asset_id) WHERE returned_at IS NULL;

CREATE FUNCTION asset_assignments_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    shared boolean;
    asset_status text;
BEGIN
    SELECT categories.shared_use, assets.status
      INTO shared, asset_status
    FROM assets
    JOIN asset_categories categories ON categories.id = assets.category_id
    WHERE assets.id = NEW.asset_id AND assets.company_id = NEW.company_id;
    IF shared IS NULL THEN
        RAISE EXCEPTION 'asset_missing' USING ERRCODE = '23503';
    END IF;
    IF TG_OP = 'INSERT' AND asset_status IN ('retired', 'disposed') THEN
        RAISE EXCEPTION 'asset_not_assignable' USING ERRCODE = '23514';
    END IF;
    IF NOT shared AND EXISTS (
        SELECT 1 FROM asset_assignments other
        WHERE other.asset_id = NEW.asset_id
          AND other.company_id = NEW.company_id
          AND other.id <> NEW.id
          AND other.handed_over_at < COALESCE(NEW.returned_at, 'infinity'::timestamptz)
          AND NEW.handed_over_at < COALESCE(other.returned_at, 'infinity'::timestamptz)
    ) THEN
        RAISE EXCEPTION 'assignment_overlap' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER asset_assignments_guard
BEFORE INSERT OR UPDATE ON asset_assignments
FOR EACH ROW
EXECUTE FUNCTION asset_assignments_guard();

CREATE TABLE asset_maintenance (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    asset_id uuid NOT NULL,
    provider_organization_id uuid REFERENCES organizations (id) ON DELETE SET NULL,
    provider_name text NOT NULL DEFAULT '',
    planned_on date,
    completed_on date,
    work_performed text NOT NULL DEFAULT '',
    defects text NOT NULL DEFAULT '',
    reading numeric,
    reading_unit text,
    result text NOT NULL DEFAULT 'pending',
    next_due date,
    next_reading numeric,
    estimate_amount numeric,
    notes text NOT NULL DEFAULT '',
    version bigint NOT NULL DEFAULT 1,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT asset_maintenance_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id),
    CONSTRAINT asset_maintenance_result_check CHECK (
        result IN ('pending', 'passed', 'failed', 'conditional')
    ),
    CONSTRAINT asset_maintenance_text_check CHECK (
        char_length(provider_name) <= 160
        AND char_length(work_performed) <= 4000
        AND char_length(defects) <= 4000
        AND char_length(notes) <= 2000
    ),
    CONSTRAINT asset_maintenance_reading_check CHECK (
        (reading IS NULL OR (reading >= 0 AND scale(reading) <= 3))
        AND (next_reading IS NULL OR (next_reading >= 0 AND scale(next_reading) <= 3))
        AND (
            (reading IS NULL AND next_reading IS NULL AND reading_unit IS NULL)
            OR reading_unit IN ('km', 'mi', 'hours')
        )
    ),
    CONSTRAINT asset_maintenance_estimate_check CHECK (
        estimate_amount IS NULL OR (
            estimate_amount >= 0
            AND scale(estimate_amount) <= 3
            AND estimate_amount <= 99999999999999999.999
        )
    ),
    CONSTRAINT asset_maintenance_version_check CHECK (version > 0)
);

CREATE INDEX asset_maintenance_asset_idx
    ON asset_maintenance (company_id, asset_id, planned_on);

CREATE TABLE asset_document_types (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    name text NOT NULL,
    applies_to text NOT NULL,
    requires_expiry boolean NOT NULL DEFAULT false,
    requires_inspection boolean NOT NULL DEFAULT false,
    personal boolean NOT NULL DEFAULT false,
    active boolean NOT NULL DEFAULT true,
    UNIQUE (company_id, id),
    CONSTRAINT asset_document_types_code_check CHECK (
        code = btrim(code) AND char_length(code) BETWEEN 1 AND 40
    ),
    CONSTRAINT asset_document_types_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 120
    ),
    CONSTRAINT asset_document_types_applies_check CHECK (
        applies_to IN ('asset', 'vehicle', 'equipment', 'person')
    )
);

CREATE UNIQUE INDEX asset_document_types_code_key
    ON asset_document_types (company_id, lower(code));

CREATE TABLE asset_requirement_rules (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    document_type_id uuid NOT NULL,
    applies_to text NOT NULL,
    category_match text NOT NULL DEFAULT 'any',
    registration_category text NOT NULL DEFAULT '',
    min_age_years integer,
    inspection_interval_months integer,
    renewal_eligible_months integer,
    coverage_months integer,
    active boolean NOT NULL DEFAULT true,
    source_note text NOT NULL DEFAULT '',
    UNIQUE (company_id, id),
    CONSTRAINT asset_requirement_rules_type_fkey
        FOREIGN KEY (company_id, document_type_id)
        REFERENCES asset_document_types (company_id, id),
    CONSTRAINT asset_requirement_rules_code_check CHECK (
        code = btrim(code) AND char_length(code) BETWEEN 1 AND 60
    ),
    CONSTRAINT asset_requirement_rules_applies_check CHECK (
        applies_to IN ('asset', 'vehicle', 'equipment', 'person')
    ),
    CONSTRAINT asset_requirement_rules_match_check CHECK (
        category_match IN ('any', 'equals', 'not_equals')
    ),
    CONSTRAINT asset_requirement_rules_numbers_check CHECK (
        (min_age_years IS NULL OR min_age_years BETWEEN 0 AND 100)
        AND (inspection_interval_months IS NULL OR inspection_interval_months BETWEEN 1 AND 120)
        AND (renewal_eligible_months IS NULL OR renewal_eligible_months BETWEEN 0 AND 36)
        AND (coverage_months IS NULL OR coverage_months BETWEEN 1 AND 36)
        AND char_length(registration_category) <= 80
        AND char_length(source_note) <= 2000
    )
);

CREATE UNIQUE INDEX asset_requirement_rules_code_key
    ON asset_requirement_rules (company_id, lower(code));

CREATE TABLE asset_guidance_notes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    title text NOT NULL,
    body text NOT NULL,
    source_url text NOT NULL,
    verified_on date NOT NULL,
    fetch_note text NOT NULL,
    UNIQUE (company_id, code),
    CONSTRAINT asset_guidance_notes_text_check CHECK (
        char_length(code) BETWEEN 1 AND 40
        AND char_length(title) BETWEEN 1 AND 160
        AND char_length(body) BETWEEN 1 AND 4000
        AND char_length(source_url) BETWEEN 1 AND 300
        AND char_length(fetch_note) BETWEEN 1 AND 2000
    )
);

CREATE TABLE asset_documents (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    vertical_id uuid,
    asset_id uuid,
    subject_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    subject_contact_id uuid REFERENCES organization_contacts (id) ON DELETE SET NULL,
    document_type_id uuid NOT NULL,
    reference_number text NOT NULL DEFAULT '',
    issuer_name text NOT NULL DEFAULT '',
    issuer_organization_id uuid REFERENCES organizations (id) ON DELETE SET NULL,
    issue_date date,
    valid_from date,
    expiry_date date,
    no_expiry boolean NOT NULL DEFAULT false,
    inspection_date date,
    next_inspection_due date,
    inspection_result text,
    defects text NOT NULL DEFAULT '',
    retest_deadline date,
    responsible_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    review_state text NOT NULL DEFAULT 'needs_review',
    reviewed_by uuid REFERENCES users (id) ON DELETE SET NULL,
    reviewed_at timestamptz,
    revoked_at timestamptz,
    revoked_by uuid REFERENCES users (id) ON DELETE SET NULL,
    predecessor_id uuid,
    exception_reason text NOT NULL DEFAULT '',
    personal boolean NOT NULL DEFAULT false,
    version bigint NOT NULL DEFAULT 1,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT asset_documents_type_fkey
        FOREIGN KEY (company_id, document_type_id)
        REFERENCES asset_document_types (company_id, id),
    CONSTRAINT asset_documents_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id),
    CONSTRAINT asset_documents_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT asset_documents_predecessor_fkey
        FOREIGN KEY (company_id, predecessor_id) REFERENCES asset_documents (company_id, id),
    CONSTRAINT asset_documents_subject_check CHECK (
        (asset_id IS NOT NULL AND subject_user_id IS NULL AND subject_contact_id IS NULL)
        OR (
            asset_id IS NULL
            AND (subject_user_id IS NOT NULL) <> (subject_contact_id IS NOT NULL)
        )
    ),
    CONSTRAINT asset_documents_reference_check CHECK (char_length(reference_number) <= 80),
    CONSTRAINT asset_documents_issuer_check CHECK (char_length(issuer_name) <= 160),
    CONSTRAINT asset_documents_defects_check CHECK (char_length(defects) <= 4000),
    CONSTRAINT asset_documents_no_expiry_check CHECK (NOT no_expiry OR expiry_date IS NULL),
    CONSTRAINT asset_documents_dates_check CHECK (
        valid_from IS NULL OR expiry_date IS NULL OR expiry_date >= valid_from
    ),
    CONSTRAINT asset_documents_result_check CHECK (
        inspection_result IS NULL
        OR inspection_result IN ('pending', 'passed', 'failed', 'conditional')
    ),
    CONSTRAINT asset_documents_review_check CHECK (
        review_state IN ('extracted', 'needs_review', 'confirmed', 'rejected')
    ),
    CONSTRAINT asset_documents_reviewer_check CHECK (
        (
            review_state IN ('confirmed', 'rejected')
            AND reviewed_at IS NOT NULL
            AND reviewed_by IS NOT NULL
        )
        OR (
            review_state IN ('extracted', 'needs_review')
            AND reviewed_at IS NULL
            AND reviewed_by IS NULL
        )
    ),
    CONSTRAINT asset_documents_revoke_check CHECK (
        (revoked_at IS NULL AND revoked_by IS NULL)
        OR revoked_at IS NOT NULL
    ),
    CONSTRAINT asset_documents_exception_check CHECK (
        exception_reason = '' OR char_length(btrim(exception_reason)) BETWEEN 8 AND 400
    ),
    CONSTRAINT asset_documents_version_check CHECK (version > 0),
    CONSTRAINT asset_documents_not_own_predecessor CHECK (predecessor_id IS DISTINCT FROM id)
);

CREATE INDEX asset_documents_asset_idx ON asset_documents (company_id, asset_id, created_at);
CREATE INDEX asset_documents_subject_idx
    ON asset_documents (company_id, subject_user_id)
    WHERE subject_user_id IS NOT NULL;
CREATE INDEX asset_documents_predecessor_idx
    ON asset_documents (predecessor_id) WHERE predecessor_id IS NOT NULL;

CREATE TABLE asset_requirement_waivers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    asset_id uuid NOT NULL,
    rule_id uuid NOT NULL,
    reason text NOT NULL,
    until_date date,
    actor_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT asset_requirement_waivers_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id),
    CONSTRAINT asset_requirement_waivers_rule_fkey
        FOREIGN KEY (company_id, rule_id) REFERENCES asset_requirement_rules (company_id, id),
    CONSTRAINT asset_requirement_waivers_reason_check CHECK (
        char_length(btrim(reason)) BETWEEN 8 AND 400
    )
);

CREATE TABLE asset_cost_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    asset_id uuid NOT NULL,
    source_kind text NOT NULL,
    source_line_id uuid NOT NULL,
    document_id uuid NOT NULL,
    purpose text NOT NULL,
    amount numeric NOT NULL,
    note text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    released_at timestamptz,
    released_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT asset_cost_allocations_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id),
    CONSTRAINT asset_cost_allocations_kind_check CHECK (
        source_kind IN ('bill_line', 'expense_line')
    ),
    CONSTRAINT asset_cost_allocations_purpose_check CHECK (
        purpose IN (
            'acquisition', 'insurance', 'registration', 'servicing', 'repair', 'fuel', 'other'
        )
    ),
    CONSTRAINT asset_cost_allocations_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999
    ),
    CONSTRAINT asset_cost_allocations_note_check CHECK (char_length(note) <= 200),
    CONSTRAINT asset_cost_allocations_release_check CHECK (
        (released_at IS NULL AND released_by IS NULL) OR released_at IS NOT NULL
    )
);

CREATE UNIQUE INDEX asset_cost_allocations_active_key
    ON asset_cost_allocations (source_kind, source_line_id, asset_id, purpose)
    WHERE released_at IS NULL;
CREATE INDEX asset_cost_allocations_asset_idx
    ON asset_cost_allocations (company_id, asset_id) WHERE released_at IS NULL;

CREATE FUNCTION asset_cost_line_amount(
    p_company uuid,
    p_kind text,
    p_line uuid
) RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT CASE
        WHEN p_kind = 'bill_line' THEN (
            SELECT CASE WHEN lines.recoverable THEN lines.net_amount
                        ELSE lines.net_amount + lines.tax_amount END
            FROM supplier_bill_lines lines
            JOIN supplier_bills bills ON bills.id = lines.bill_id
            WHERE lines.id = p_line AND bills.company_id = p_company AND bills.state = 'posted'
        )
        WHEN p_kind = 'expense_line' THEN (
            SELECT CASE WHEN lines.recoverable THEN lines.net_amount
                        ELSE lines.net_amount + lines.tax_amount END
            FROM direct_expense_lines lines
            JOIN direct_expenses expenses ON expenses.id = lines.expense_id
            WHERE lines.id = p_line
              AND expenses.company_id = p_company
              AND expenses.state = 'posted'
        )
    END;
$$;

CREATE FUNCTION asset_cost_allocations_guard() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    line_cost numeric;
    taken numeric;
BEGIN
    IF NEW.released_at IS NOT NULL THEN
        RETURN NEW;
    END IF;
    line_cost := asset_cost_line_amount(NEW.company_id, NEW.source_kind, NEW.source_line_id);
    IF line_cost IS NULL THEN
        RAISE EXCEPTION 'cost_line_not_posted' USING ERRCODE = '23514';
    END IF;
    SELECT COALESCE(SUM(amount), 0) INTO taken
    FROM asset_cost_allocations
    WHERE source_kind = NEW.source_kind
      AND source_line_id = NEW.source_line_id
      AND released_at IS NULL;
    IF taken > line_cost THEN
        RAISE EXCEPTION 'allocation_over_cost' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER asset_cost_allocations_guard
AFTER INSERT OR UPDATE ON asset_cost_allocations
FOR EACH ROW
EXECUTE FUNCTION asset_cost_allocations_guard();

CREATE FUNCTION asset_cost_allocations_release_only() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.asset_id IS DISTINCT FROM OLD.asset_id
       OR NEW.source_kind IS DISTINCT FROM OLD.source_kind
       OR NEW.source_line_id IS DISTINCT FROM OLD.source_line_id
       OR NEW.document_id IS DISTINCT FROM OLD.document_id
       OR NEW.purpose IS DISTINCT FROM OLD.purpose
       OR NEW.amount IS DISTINCT FROM OLD.amount
       OR OLD.released_at IS NOT NULL THEN
        RAISE EXCEPTION 'allocation_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER asset_cost_allocations_release_only
BEFORE UPDATE ON asset_cost_allocations
FOR EACH ROW
EXECUTE FUNCTION asset_cost_allocations_release_only();

CREATE TABLE asset_notifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    asset_id uuid,
    document_id uuid,
    kind text NOT NULL,
    offset_days integer NOT NULL,
    anchor_date date NOT NULL,
    dedupe_key text NOT NULL,
    activity_id uuid,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT asset_notifications_kind_check CHECK (
        kind IN ('expiry', 'inspection', 'retest', 'reading')
    ),
    CONSTRAINT asset_notifications_key_check CHECK (
        char_length(dedupe_key) BETWEEN 1 AND 200
    ),
    CONSTRAINT asset_notifications_offset_check CHECK (offset_days BETWEEN -1 AND 366)
);

CREATE UNIQUE INDEX asset_notifications_dedupe_key
    ON asset_notifications (company_id, dedupe_key);

CREATE TABLE asset_scheduler_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    company_date date,
    created_count integer NOT NULL DEFAULT 0,
    note text NOT NULL DEFAULT ''
);

ALTER TABLE record_notes DROP CONSTRAINT record_notes_kind_check;
ALTER TABLE record_notes ADD CONSTRAINT record_notes_kind_check CHECK (
    record_kind IN (
        'sales_quotation', 'sales_invoice', 'customer_receipt', 'customer_correction',
        'supplier_bill', 'direct_expense', 'supplier_payment', 'supplier_correction',
        'organization', 'job', 'journal',
        'asset', 'asset_document', 'asset_assignment', 'asset_maintenance'
    )
);

ALTER TABLE record_activities DROP CONSTRAINT record_activities_kind_check;
ALTER TABLE record_activities ADD CONSTRAINT record_activities_kind_check CHECK (
    record_kind IN (
        'sales_quotation', 'sales_invoice', 'customer_receipt', 'customer_correction',
        'supplier_bill', 'direct_expense', 'supplier_payment', 'supplier_correction',
        'organization', 'job', 'journal',
        'asset', 'asset_document', 'asset_assignment', 'asset_maintenance'
    )
);

ALTER TABLE record_activities ADD COLUMN source_key text;
ALTER TABLE record_activities ADD CONSTRAINT record_activities_source_key_check CHECK (
    source_key IS NULL OR char_length(source_key) BETWEEN 1 AND 200
);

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
            'asset_allocation'
        )
    )
);

ALTER TABLE document_attachments DROP CONSTRAINT document_attachments_kind_check;
ALTER TABLE document_attachments ADD CONSTRAINT document_attachments_kind_check CHECK (
    source_kind IN (
        'supplier_bill', 'direct_expense', 'supplier_payment',
        'customer_invoice', 'customer_receipt', 'bank_transfer', 'cheque',
        'asset', 'asset_document', 'asset_maintenance'
    )
);

ALTER TABLE document_attachments DROP CONSTRAINT document_attachments_category_check;
ALTER TABLE document_attachments ADD CONSTRAINT document_attachments_category_check CHECK (
    (
        category = 'payment_proof' AND source_kind = 'customer_invoice'
    )
    OR (
        category = 'supplier_receipt'
        AND source_kind IN ('supplier_bill', 'direct_expense', 'supplier_payment')
    )
    OR category IN ('supporting', 'other')
    OR (
        category = 'photo'
        AND source_kind IN ('asset', 'asset_document', 'asset_maintenance')
    )
);

ALTER TABLE import_sessions DROP CONSTRAINT import_sessions_type_check;
ALTER TABLE import_sessions ADD CONSTRAINT import_sessions_type_check CHECK (
    import_type IN (
        'customers', 'suppliers', 'customer_invoices', 'supplier_bills',
        'expenses', 'customer_receipts', 'supplier_payments', 'party_openings',
        'assets'
    )
);

ALTER TABLE import_mapping_profiles DROP CONSTRAINT import_mapping_profiles_type_check;
ALTER TABLE import_mapping_profiles ADD CONSTRAINT import_mapping_profiles_type_check CHECK (
    import_type IN (
        'customers', 'suppliers', 'customer_invoices', 'supplier_bills',
        'expenses', 'customer_receipts', 'supplier_payments', 'party_openings',
        'assets'
    )
);

CREATE FUNCTION seed_asset_defaults(p_company uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO asset_categories (company_id, code, name, kind, shared_use)
    SELECT p_company, seed.code, seed.name, seed.kind, false
    FROM (VALUES
        ('vehicles', 'Vehicles', 'vehicle'),
        ('computers', 'Computers', 'computer'),
        ('furniture', 'Furniture', 'furniture'),
        ('tools', 'Tools', 'tool'),
        ('machinery', 'Machinery', 'machinery'),
        ('equipment', 'Equipment', 'equipment')
    ) AS seed(code, name, kind)
    WHERE NOT EXISTS (
        SELECT 1 FROM asset_categories existing
        WHERE existing.company_id = p_company AND lower(existing.code) = seed.code
    );

    INSERT INTO asset_document_types (
        company_id, code, name, applies_to, requires_expiry, requires_inspection, personal
    )
    SELECT p_company, seed.code, seed.name, seed.applies_to,
           seed.requires_expiry, seed.requires_inspection, seed.personal
    FROM (VALUES
        ('vehicle_registration', 'Vehicle registration', 'vehicle', true, false, false),
        ('technical_inspection', 'Technical inspection', 'vehicle', false, true, false),
        ('vehicle_insurance', 'Vehicle insurance', 'vehicle', true, false, false),
        ('equipment_certificate', 'Equipment certificate', 'equipment', false, true, false),
        ('warranty', 'Warranty', 'asset', false, false, false),
        ('lease_agreement', 'Lease or rental agreement', 'asset', true, false, false),
        ('driver_licence', 'Driver licence', 'person', true, false, true),
        ('other', 'Other document', 'asset', false, false, false)
    ) AS seed(code, name, applies_to, requires_expiry, requires_inspection, personal)
    WHERE NOT EXISTS (
        SELECT 1 FROM asset_document_types existing
        WHERE existing.company_id = p_company AND lower(existing.code) = seed.code
    );

    INSERT INTO asset_requirement_rules (
        company_id, code, document_type_id, applies_to, category_match,
        registration_category, min_age_years, inspection_interval_months,
        renewal_eligible_months, coverage_months, source_note
    )
    SELECT p_company, seed.code, types.id, seed.applies_to, seed.category_match,
           seed.registration_category, seed.min_age_years, seed.interval_months,
           seed.eligible_months, seed.coverage_months, seed.note
    FROM (VALUES
        (
            'bh_registration_window', 'vehicle_registration', 'vehicle', 'any', '',
            NULL::integer, NULL::integer, 3, NULL::integer,
            'GDT: registration renewal is allowed during the 3 months before the current renewal date. This is eligibility, not an expiry period and not a reminder.'
        ),
        (
            'bh_inspection_private', 'technical_inspection', 'vehicle', 'equals', 'Private',
            5, 12, NULL::integer, NULL::integer,
            'GDT: inspection is required annually for Private registration only once the vehicle age has exceeded 5 years. Twelve months is the configured inspection interval. It is not an expiry printed onto a test paper.'
        ),
        (
            'bh_inspection_other', 'technical_inspection', 'vehicle', 'not_equals', 'Private',
            NULL::integer, 12, NULL::integer, NULL::integer,
            'GDT: inspection is required annually for vehicles that do not hold Private registration. A blank category is unresolved and is not treated as Private.'
        ),
        (
            'bh_insurance_registration_year', 'vehicle_insurance', 'vehicle', 'any', '',
            NULL::integer, NULL::integer, NULL::integer, 12,
            'GDT: insurance used for registration renewal must be at least third party and valid for one full year from the registration month. The policy expiry remains the date on the policy.'
        )
    ) AS seed(
        code, type_code, applies_to, category_match, registration_category,
        min_age_years, interval_months, eligible_months, coverage_months, note
    )
    JOIN asset_document_types types
      ON types.company_id = p_company AND types.code = seed.type_code
    WHERE NOT EXISTS (
        SELECT 1 FROM asset_requirement_rules existing
        WHERE existing.company_id = p_company AND lower(existing.code) = lower(seed.code)
    );

    INSERT INTO asset_company_settings (company_id)
    VALUES (p_company)
    ON CONFLICT (company_id) DO NOTHING;

    INSERT INTO asset_guidance_notes (
        company_id, code, title, body, source_url, verified_on, fetch_note
    )
    VALUES (
        p_company,
        'bh_gdt_registration',
        'Bahrain GDT vehicle registration renewal',
        'Vehicles Registration Renewal is allowed during 3 months prior to the current renewal date. Inspection is required annually for all vehicles except those who hold the registration type Private, where this condition is applied when the vehicle age has exceeded 5 years. The insurance must be at least third party insurance and valid for one full year starting from the month of vehicle registration. These sentences are configurable defaults. An uploaded file is not authentication of a certificate and is not a GDT result.',
        'https://services.bahrain.bh/wps/portal/gdt_en',
        DATE '2026-11-12',
        'On 12 November 2026 a direct fetch of https://www.bahrain.bh/wps/portal/en/BNP/ServicesCatalogue/GSX-UI-PServiceDetails?psID=3195 and https://services.bahrain.bh/wps/portal/VehicleRegistrationRenewal_en returned HTTP 403. psID 3195 was not quoted. The conditions are the GDT Vehicle Registration Renewal text indexed from the GDT English portal on that date.'
    )
    ON CONFLICT (company_id, code) DO NOTHING;
END;
$$;

CREATE FUNCTION seed_asset_defaults_for_company() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM seed_asset_defaults(NEW.id);
    RETURN NEW;
END;
$$;

CREATE TRIGGER companies_seed_asset_defaults
AFTER INSERT ON companies
FOR EACH ROW
EXECUTE FUNCTION seed_asset_defaults_for_company();

SELECT seed_asset_defaults(id) FROM companies;

REVOKE ALL ON TABLE
    asset_categories, asset_company_settings, assets, asset_ownership_events,
    asset_vehicles, asset_readings, asset_assignments, asset_maintenance,
    asset_document_types, asset_requirement_rules, asset_guidance_notes,
    asset_documents, asset_requirement_waivers, asset_cost_allocations,
    asset_notifications, asset_scheduler_runs
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON
    asset_categories, asset_company_settings, assets, asset_ownership_events,
    asset_vehicles, asset_readings, asset_assignments, asset_maintenance,
    asset_document_types, asset_requirement_rules, asset_guidance_notes,
    asset_documents, asset_requirement_waivers, asset_cost_allocations,
    asset_notifications, asset_scheduler_runs
TO zoom_app;

REVOKE DELETE, TRUNCATE ON
    asset_categories, asset_company_settings, assets, asset_ownership_events,
    asset_vehicles, asset_readings, asset_assignments, asset_maintenance,
    asset_document_types, asset_requirement_rules, asset_guidance_notes,
    asset_documents, asset_requirement_waivers, asset_cost_allocations,
    asset_notifications, asset_scheduler_runs
FROM zoom_app;

REVOKE ALL ON FUNCTION
    assets_company_immutable(), asset_assignments_guard(),
    asset_cost_line_amount(uuid, text, uuid), asset_cost_allocations_guard(),
    asset_cost_allocations_release_only(), seed_asset_defaults(uuid),
    seed_asset_defaults_for_company()
FROM PUBLIC;
