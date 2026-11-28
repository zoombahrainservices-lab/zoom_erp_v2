-- Staff, company documents, and configurable reminders.
-- A reminder date does not post a journal. A replacement document does not
-- erase the previous one or prove that the file is authentic.
-- No statutory due date, fee, or interval is inserted here.

ALTER TABLE asset_document_types DROP CONSTRAINT asset_document_types_applies_check;
ALTER TABLE asset_document_types ADD CONSTRAINT asset_document_types_applies_check CHECK (
    applies_to IN (
        'asset', 'vehicle', 'equipment', 'person',
        'company', 'staff', 'party', 'financial'
    )
);

ALTER TABLE asset_documents ADD COLUMN company_scope boolean NOT NULL DEFAULT false;

ALTER TABLE asset_documents DROP CONSTRAINT asset_documents_subject_check;
ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_subject_check CHECK (
    (
        asset_id IS NOT NULL
        AND subject_user_id IS NULL
        AND subject_contact_id IS NULL
        AND NOT company_scope
    )
    OR (
        asset_id IS NULL
        AND (subject_user_id IS NOT NULL) <> (subject_contact_id IS NOT NULL)
        AND NOT company_scope
    )
    OR (
        company_scope
        AND asset_id IS NULL
        AND subject_user_id IS NULL
        AND subject_contact_id IS NULL
    )
);

CREATE TABLE asset_document_links (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    document_id uuid NOT NULL,
    record_kind text NOT NULL,
    record_id uuid NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT asset_document_links_document_fkey
        FOREIGN KEY (company_id, document_id)
        REFERENCES asset_documents (company_id, id) ON DELETE CASCADE,
    CONSTRAINT asset_document_links_once UNIQUE (company_id, document_id, record_kind, record_id),
    CONSTRAINT asset_document_links_kind_check CHECK (
        record_kind IN (
            'organization', 'staff_member', 'asset', 'job',
            'sales_invoice', 'supplier_bill', 'direct_expense',
            'customer_receipt', 'supplier_payment'
        )
    )
);

CREATE INDEX asset_document_links_record_idx
    ON asset_document_links (company_id, record_kind, record_id);

CREATE TABLE staff_members (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    vertical_id uuid,
    staff_number text NOT NULL,
    name text NOT NULL,
    status text NOT NULL DEFAULT 'active',
    department text NOT NULL DEFAULT '',
    job_title text NOT NULL DEFAULT '',
    work_location text NOT NULL DEFAULT '',
    phone text NOT NULL DEFAULT '',
    email text NOT NULL DEFAULT '',
    hired_on date,
    left_on date,
    user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    organization_id uuid REFERENCES organizations (id) ON DELETE SET NULL,
    contact_id uuid REFERENCES organization_contacts (id) ON DELETE SET NULL,
    contract_reference text NOT NULL DEFAULT '',
    contract_start date,
    contract_end date,
    version bigint NOT NULL DEFAULT 1,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT staff_members_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT staff_members_number_check CHECK (
        staff_number = btrim(staff_number) AND char_length(staff_number) BETWEEN 1 AND 40
    ),
    CONSTRAINT staff_members_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 160
    ),
    CONSTRAINT staff_members_status_check CHECK (status IN ('active', 'left', 'suspended')),
    CONSTRAINT staff_members_text_check CHECK (
        char_length(department) <= 80
        AND char_length(job_title) <= 80
        AND char_length(work_location) <= 120
        AND char_length(phone) <= 40
        AND char_length(email) <= 120
        AND char_length(contract_reference) <= 80
    ),
    CONSTRAINT staff_members_dates_check CHECK (
        left_on IS NULL OR hired_on IS NULL OR left_on >= hired_on
    ),
    CONSTRAINT staff_members_contract_dates_check CHECK (
        contract_end IS NULL OR contract_start IS NULL OR contract_end >= contract_start
    ),
    CONSTRAINT staff_members_version_check CHECK (version > 0)
);

CREATE UNIQUE INDEX staff_members_number_key
    ON staff_members (company_id, lower(staff_number));

CREATE TABLE staff_schedules (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    staff_id uuid NOT NULL,
    weekday smallint NOT NULL,
    start_minute integer NOT NULL,
    end_minute integer NOT NULL,
    overnight boolean NOT NULL DEFAULT false,
    CONSTRAINT staff_schedules_staff_fkey
        FOREIGN KEY (company_id, staff_id) REFERENCES staff_members (company_id, id) ON DELETE CASCADE,
    CONSTRAINT staff_schedules_day_check CHECK (weekday BETWEEN 0 AND 6),
    CONSTRAINT staff_schedules_minutes_check CHECK (
        start_minute BETWEEN 0 AND 1439
        AND end_minute BETWEEN 0 AND 1439
        AND (overnight OR end_minute > start_minute)
    ),
    UNIQUE (company_id, staff_id, weekday)
);

CREATE TABLE staff_attendance (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    staff_id uuid NOT NULL,
    work_date date NOT NULL,
    status text NOT NULL,
    check_in smallint,
    check_out smallint,
    overnight boolean NOT NULL DEFAULT false,
    notes text NOT NULL DEFAULT '',
    source text NOT NULL DEFAULT 'manual',
    version bigint NOT NULL DEFAULT 1,
    updated_by uuid REFERENCES users (id) ON DELETE SET NULL,
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, staff_id, work_date),
    CONSTRAINT staff_attendance_staff_fkey
        FOREIGN KEY (company_id, staff_id) REFERENCES staff_members (company_id, id) ON DELETE CASCADE,
    CONSTRAINT staff_attendance_status_check CHECK (
        status IN ('present', 'absent', 'leave', 'day_off')
    ),
    CONSTRAINT staff_attendance_minutes_check CHECK (
        (check_in IS NULL OR check_in BETWEEN 0 AND 1439)
        AND (check_out IS NULL OR check_out BETWEEN 0 AND 1439)
        AND (
            check_in IS NULL OR check_out IS NULL OR overnight OR check_out >= check_in
        )
    ),
    CONSTRAINT staff_attendance_notes_check CHECK (char_length(notes) <= 1000),
    CONSTRAINT staff_attendance_source_check CHECK (source IN ('check', 'manual')),
    CONSTRAINT staff_attendance_version_check CHECK (version > 0),
    UNIQUE (company_id, id)
);

CREATE INDEX staff_attendance_date_idx
    ON staff_attendance (company_id, work_date, staff_id);

CREATE TABLE staff_attendance_corrections (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    attendance_id uuid NOT NULL,
    reason text NOT NULL,
    previous_status text NOT NULL,
    next_status text NOT NULL,
    actor_id uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT staff_attendance_corrections_attendance_fkey
        FOREIGN KEY (company_id, attendance_id) REFERENCES staff_attendance (company_id, id) ON DELETE CASCADE,
    CONSTRAINT staff_attendance_corrections_reason_check CHECK (
        char_length(btrim(reason)) BETWEEN 8 AND 400
    )
);

CREATE TABLE company_obligations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    kind text NOT NULL,
    title text NOT NULL,
    organization_id uuid REFERENCES organizations (id) ON DELETE SET NULL,
    staff_id uuid,
    asset_id uuid,
    account_reference text NOT NULL DEFAULT '',
    responsible_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    escalation_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    recurrence text NOT NULL DEFAULT 'none',
    interval_months integer,
    month_end boolean NOT NULL DEFAULT false,
    next_due date NOT NULL,
    reminder_offsets integer[] NOT NULL DEFAULT ARRAY[14, 7, 0, -1],
    status text NOT NULL DEFAULT 'active',
    snooze_until date,
    document_id uuid,
    linked_bill_id uuid,
    linked_receipt_id uuid,
    source_note text NOT NULL DEFAULT '',
    version bigint NOT NULL DEFAULT 1,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT company_obligations_staff_fkey
        FOREIGN KEY (company_id, staff_id) REFERENCES staff_members (company_id, id) ON DELETE SET NULL,
    CONSTRAINT company_obligations_asset_fkey
        FOREIGN KEY (company_id, asset_id) REFERENCES assets (company_id, id) ON DELETE SET NULL,
    CONSTRAINT company_obligations_document_fkey
        FOREIGN KEY (company_id, document_id) REFERENCES asset_documents (company_id, id) ON DELETE SET NULL,
    CONSTRAINT company_obligations_kind_check CHECK (
        kind IN (
            'ewa', 'cpr', 'passport', 'rp', 'visa', 'insurance',
            'lmra', 'gosi', 'echannel', 'staff_contract', 'other'
        )
    ),
    CONSTRAINT company_obligations_title_check CHECK (
        title = btrim(title) AND char_length(title) BETWEEN 1 AND 160
    ),
    CONSTRAINT company_obligations_recurrence_check CHECK (
        recurrence IN ('none', 'monthly', 'yearly', 'custom')
        AND (
            recurrence <> 'custom'
            OR (interval_months IS NOT NULL AND interval_months BETWEEN 1 AND 36)
        )
    ),
    CONSTRAINT company_obligations_offsets_check CHECK (
        cardinality(reminder_offsets) BETWEEN 1 AND 8
    ),
    CONSTRAINT company_obligations_status_check CHECK (
        status IN ('active', 'snoozed', 'completed', 'cancelled')
    ),
    CONSTRAINT company_obligations_reference_check CHECK (
        char_length(account_reference) <= 80 AND char_length(source_note) <= 2000
    ),
    CONSTRAINT company_obligations_version_check CHECK (version > 0)
);

CREATE INDEX company_obligations_due_idx
    ON company_obligations (company_id, status, next_due);

CREATE TABLE sales_invoice_copies (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    invoice_id uuid NOT NULL,
    copied_from_id uuid NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, invoice_id),
    CONSTRAINT sales_invoice_copies_invoice_fkey
        FOREIGN KEY (invoice_id) REFERENCES sales_invoices (id) ON DELETE CASCADE,
    CONSTRAINT sales_invoice_copies_source_fkey
        FOREIGN KEY (copied_from_id) REFERENCES sales_invoices (id),
    CONSTRAINT sales_invoice_copies_distinct_check CHECK (invoice_id <> copied_from_id)
);

ALTER TABLE asset_notifications DROP CONSTRAINT asset_notifications_kind_check;
ALTER TABLE asset_notifications ADD CONSTRAINT asset_notifications_kind_check CHECK (
    kind IN ('expiry', 'inspection', 'retest', 'reading', 'obligation')
);

ALTER TABLE import_sessions DROP CONSTRAINT import_sessions_type_check;
ALTER TABLE import_sessions ADD CONSTRAINT import_sessions_type_check CHECK (
    import_type IN (
        'customers', 'suppliers', 'customer_invoices', 'supplier_bills',
        'expenses', 'customer_receipts', 'supplier_payments', 'party_openings',
        'assets', 'staff_records', 'company_documents'
    )
);

ALTER TABLE import_mapping_profiles DROP CONSTRAINT import_mapping_profiles_type_check;
ALTER TABLE import_mapping_profiles ADD CONSTRAINT import_mapping_profiles_type_check CHECK (
    import_type IN (
        'customers', 'suppliers', 'customer_invoices', 'supplier_bills',
        'expenses', 'customer_receipts', 'supplier_payments', 'party_openings',
        'assets', 'staff_records', 'company_documents'
    )
);

ALTER TABLE record_activities DROP CONSTRAINT record_activities_kind_check;
ALTER TABLE record_activities ADD CONSTRAINT record_activities_kind_check CHECK (
    record_kind IN (
        'sales_quotation', 'sales_invoice', 'customer_receipt', 'customer_correction',
        'supplier_bill', 'direct_expense', 'supplier_payment', 'supplier_correction',
        'organization', 'job', 'journal',
        'asset', 'asset_document', 'asset_assignment', 'asset_maintenance',
        'staff_member', 'company_obligation'
    )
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
            'asset_allocation', 'staff_member', 'company_obligation'
        )
    )
);

INSERT INTO asset_document_types (
    company_id, code, name, applies_to, requires_expiry, requires_inspection, personal
)
SELECT companies.id, seed.code, seed.name, seed.applies_to,
       seed.requires_expiry, false, seed.personal
FROM companies
CROSS JOIN (VALUES
    ('invoice_copy', 'Invoice', 'financial', false, false),
    ('supplier_bill_copy', 'Bill', 'financial', false, false),
    ('expense_support', 'Expense', 'financial', false, false),
    ('agreement', 'Agreement', 'company', false, false),
    ('residence_permit', 'RP / residence permit', 'staff', true, true),
    ('visa', 'Visa', 'staff', true, true),
    ('cpr', 'CPR', 'staff', true, true),
    ('passport', 'Passport', 'staff', true, true),
    ('staff_contract', 'Staff contract', 'staff', false, true),
    ('company_other', 'Other company document', 'company', false, false)
) AS seed(code, name, applies_to, requires_expiry, personal)
WHERE NOT EXISTS (
    SELECT 1 FROM asset_document_types existing
    WHERE existing.company_id = companies.id AND lower(existing.code) = seed.code
);

CREATE OR REPLACE FUNCTION seed_company_document_types(p_company uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO asset_document_types (
        company_id, code, name, applies_to, requires_expiry, requires_inspection, personal
    )
    SELECT p_company, seed.code, seed.name, seed.applies_to,
           seed.requires_expiry, false, seed.personal
    FROM (VALUES
        ('invoice_copy', 'Invoice', 'financial', false, false),
        ('supplier_bill_copy', 'Bill', 'financial', false, false),
        ('expense_support', 'Expense', 'financial', false, false),
        ('agreement', 'Agreement', 'company', false, false),
        ('residence_permit', 'RP / residence permit', 'staff', true, true),
        ('visa', 'Visa', 'staff', true, true),
        ('cpr', 'CPR', 'staff', true, true),
        ('passport', 'Passport', 'staff', true, true),
        ('staff_contract', 'Staff contract', 'staff', false, true),
        ('company_other', 'Other company document', 'company', false, false)
    ) AS seed(code, name, applies_to, requires_expiry, personal)
    WHERE NOT EXISTS (
        SELECT 1 FROM asset_document_types existing
        WHERE existing.company_id = p_company AND lower(existing.code) = seed.code
    );
END;
$$;

CREATE OR REPLACE FUNCTION seed_asset_defaults_for_company() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM seed_asset_defaults(NEW.id);
    PERFORM seed_company_document_types(NEW.id);
    RETURN NEW;
END;
$$;

REVOKE ALL ON TABLE
    asset_document_links, staff_members, staff_schedules, staff_attendance,
    staff_attendance_corrections, company_obligations, sales_invoice_copies
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON
    asset_document_links, staff_members, staff_schedules, staff_attendance,
    company_obligations, sales_invoice_copies
TO zoom_app;

GRANT SELECT, INSERT ON staff_attendance_corrections TO zoom_app;

REVOKE DELETE, TRUNCATE ON
    asset_document_links, staff_members, staff_schedules, staff_attendance,
    staff_attendance_corrections, company_obligations, sales_invoice_copies
FROM zoom_app;
