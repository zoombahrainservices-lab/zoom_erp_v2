-- Import Centre staging. A file stored here is not a customer, invoice,
-- bill, receipt, payment, opening, or journal. Business records are written
-- later by the same functions used for manual entry.

CREATE TABLE import_sessions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    vertical_id uuid,
    group_context boolean NOT NULL DEFAULT false,
    import_type text NOT NULL,
    status text NOT NULL DEFAULT 'open',
    source_system text NOT NULL DEFAULT '',
    historical boolean NOT NULL DEFAULT false,
    cutoff_date date,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    dataset_token text NOT NULL DEFAULT '',
    validated_token text NOT NULL DEFAULT '',
    reviews_accepted boolean NOT NULL DEFAULT false,
    cancel_requested boolean NOT NULL DEFAULT false,
    options jsonb NOT NULL DEFAULT '{}'::jsonb,
    summary jsonb NOT NULL DEFAULT '{}'::jsonb,
    version bigint NOT NULL DEFAULT 1,
    CONSTRAINT import_sessions_company_id_key UNIQUE (company_id, id),
    CONSTRAINT import_sessions_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT import_sessions_type_check CHECK (import_type IN (
        'customers', 'suppliers', 'customer_invoices', 'supplier_bills',
        'expenses', 'customer_receipts', 'supplier_payments', 'party_openings'
    )),
    CONSTRAINT import_sessions_status_check CHECK (status IN (
        'open', 'uploaded', 'mapped', 'validated', 'approved',
        'committing', 'completed', 'cancelled', 'interrupted'
    )),
    CONSTRAINT import_sessions_source_check CHECK (char_length(source_system) <= 80),
    CONSTRAINT import_sessions_token_check CHECK (
        char_length(dataset_token) <= 64 AND char_length(validated_token) <= 64
    ),
    CONSTRAINT import_sessions_version_check CHECK (version > 0)
);

CREATE INDEX import_sessions_company_idx
    ON import_sessions (company_id, updated_at DESC, id DESC);

CREATE TABLE import_files (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL,
    session_id uuid NOT NULL,
    original_name text NOT NULL,
    format text NOT NULL,
    sha256 text NOT NULL,
    byte_size bigint NOT NULL,
    uploaded_by uuid REFERENCES users (id) ON DELETE SET NULL,
    uploaded_at timestamptz NOT NULL DEFAULT now(),
    duplicate_file boolean NOT NULL DEFAULT false,
    note text NOT NULL DEFAULT '',
    CONSTRAINT import_files_session_fkey
        FOREIGN KEY (company_id, session_id) REFERENCES import_sessions (company_id, id) ON DELETE CASCADE,
    CONSTRAINT import_files_one_per_session UNIQUE (session_id),
    CONSTRAINT import_files_format_check CHECK (format IN (
        'csv', 'xlsx', 'pdf', 'jpeg', 'png', 'docx'
    )),
    CONSTRAINT import_files_name_check CHECK (char_length(original_name) BETWEEN 1 AND 180),
    CONSTRAINT import_files_hash_check CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    CONSTRAINT import_files_size_check CHECK (byte_size > 0 AND byte_size <= 20971520),
    CONSTRAINT import_files_note_check CHECK (char_length(note) <= 2000)
);

CREATE INDEX import_files_hash_idx ON import_files (company_id, sha256);

CREATE TABLE import_sheets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL,
    session_id uuid NOT NULL,
    position integer NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    included boolean NOT NULL DEFAULT false,
    header_row integer,
    data_start integer,
    data_end integer,
    include_hidden boolean NOT NULL DEFAULT false,
    row_count integer NOT NULL,
    column_count integer NOT NULL,
    grid jsonb NOT NULL,
    notes jsonb NOT NULL DEFAULT '[]'::jsonb,
    CONSTRAINT import_sheets_session_fkey
        FOREIGN KEY (company_id, session_id) REFERENCES import_sessions (company_id, id) ON DELETE CASCADE,
    CONSTRAINT import_sheets_position_key UNIQUE (session_id, position),
    CONSTRAINT import_sheets_kind_check CHECK (kind IN ('worksheet', 'page', 'table')),
    CONSTRAINT import_sheets_name_check CHECK (char_length(name) BETWEEN 1 AND 120),
    CONSTRAINT import_sheets_counts_check CHECK (
        row_count >= 0 AND row_count <= 5000
        AND column_count >= 0 AND column_count <= 40
        AND position >= 0 AND position < 30
    )
);

CREATE TABLE import_documents (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL,
    session_id uuid NOT NULL,
    position integer NOT NULL,
    source_key text NOT NULL DEFAULT '',
    action text NOT NULL DEFAULT 'create',
    status text NOT NULL DEFAULT 'pending',
    target_id uuid,
    target_version bigint,
    payload jsonb NOT NULL,
    calculated jsonb NOT NULL DEFAULT '{}'::jsonb,
    idempotency_key text,
    committed_kind text,
    committed_id uuid,
    CONSTRAINT import_documents_session_fkey
        FOREIGN KEY (company_id, session_id) REFERENCES import_sessions (company_id, id) ON DELETE CASCADE,
    CONSTRAINT import_documents_position_key UNIQUE (session_id, position),
    CONSTRAINT import_documents_action_check CHECK (action IN ('create', 'update', 'skip')),
    CONSTRAINT import_documents_status_check CHECK (status IN (
        'pending', 'valid', 'invalid', 'committed', 'skipped', 'conflict', 'approved'
    )),
    CONSTRAINT import_documents_key_check CHECK (
        idempotency_key IS NULL OR char_length(idempotency_key) BETWEEN 8 AND 80
    ),
    CONSTRAINT import_documents_source_check CHECK (char_length(source_key) <= 80)
);

CREATE INDEX import_documents_session_idx
    ON import_documents (session_id, position);

CREATE TABLE import_issues (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL,
    session_id uuid NOT NULL,
    document_id uuid,
    sheet_name text NOT NULL DEFAULT '',
    source_row integer,
    field text NOT NULL DEFAULT '',
    original_value text NOT NULL DEFAULT '',
    severity text NOT NULL,
    code text NOT NULL,
    message text NOT NULL,
    suggestion text NOT NULL DEFAULT '',
    CONSTRAINT import_issues_session_fkey
        FOREIGN KEY (company_id, session_id) REFERENCES import_sessions (company_id, id) ON DELETE CASCADE,
    CONSTRAINT import_issues_severity_check CHECK (severity IN ('error', 'warning', 'review')),
    CONSTRAINT import_issues_lengths_check CHECK (
        char_length(sheet_name) <= 120
        AND char_length(field) <= 80
        AND char_length(original_value) <= 500
        AND char_length(code) <= 80
        AND char_length(message) <= 500
        AND char_length(suggestion) <= 500
    )
);

CREATE INDEX import_issues_session_idx ON import_issues (session_id, severity, id);

CREATE TABLE import_mapping_profiles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    import_type text NOT NULL,
    source_system text NOT NULL DEFAULT '',
    name text NOT NULL,
    headers jsonb NOT NULL,
    mapping jsonb NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT import_mapping_profiles_type_check CHECK (import_type IN (
        'customers', 'suppliers', 'customer_invoices', 'supplier_bills',
        'expenses', 'customer_receipts', 'supplier_payments', 'party_openings'
    )),
    CONSTRAINT import_mapping_profiles_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 80
    ),
    CONSTRAINT import_mapping_profiles_source_check CHECK (char_length(source_system) <= 80)
);

CREATE UNIQUE INDEX import_mapping_profiles_name_key
    ON import_mapping_profiles (company_id, import_type, lower(source_system), lower(name));

CREATE TABLE import_external_ids (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    source_system text NOT NULL,
    record_type text NOT NULL,
    external_id text NOT NULL,
    record_kind text NOT NULL,
    record_id uuid NOT NULL,
    session_id uuid NOT NULL,
    PRIMARY KEY (company_id, source_system, record_type, external_id),
    CONSTRAINT import_external_ids_lengths_check CHECK (
        char_length(source_system) BETWEEN 1 AND 80
        AND char_length(record_type) BETWEEN 1 AND 40
        AND char_length(external_id) BETWEEN 1 AND 80
        AND char_length(record_kind) BETWEEN 1 AND 40
    )
);

CREATE TABLE import_outcomes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL,
    session_id uuid NOT NULL,
    document_id uuid NOT NULL,
    action text NOT NULL,
    record_kind text NOT NULL,
    record_id uuid NOT NULL,
    record_version bigint,
    before_snapshot jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    undone_at timestamptz,
    CONSTRAINT import_outcomes_session_fkey
        FOREIGN KEY (company_id, session_id) REFERENCES import_sessions (company_id, id) ON DELETE CASCADE,
    CONSTRAINT import_outcomes_document_key UNIQUE (session_id, document_id),
    CONSTRAINT import_outcomes_action_check CHECK (action IN ('created', 'updated', 'posted'))
);

CREATE INDEX import_outcomes_record_idx
    ON import_outcomes (company_id, record_kind, record_id);

REVOKE ALL ON TABLE
    import_sessions,
    import_files,
    import_sheets,
    import_documents,
    import_issues,
    import_mapping_profiles,
    import_external_ids,
    import_outcomes
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE, DELETE ON
    import_sessions,
    import_files,
    import_sheets,
    import_documents,
    import_issues,
    import_mapping_profiles,
    import_external_ids,
    import_outcomes
TO zoom_app;

REVOKE TRUNCATE ON
    import_sessions,
    import_files,
    import_sheets,
    import_documents,
    import_issues,
    import_mapping_profiles,
    import_external_ids,
    import_outcomes
FROM zoom_app;
