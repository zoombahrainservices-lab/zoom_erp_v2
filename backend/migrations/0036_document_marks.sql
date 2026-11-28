-- Named stamp and signature images for printed documents.
-- These are visual marks. They are not cryptographic signatures.
-- A saved document keeps the version it was given. Replacing or archiving
-- an image adds or hides the current version and does not rewrite that row.
-- Files use the same company/id storage key as other local attachment files.

CREATE TABLE document_marks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    kind text NOT NULL,
    name text NOT NULL,
    archived_at timestamptz,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT document_marks_kind_check CHECK (kind IN ('stamp', 'signature')),
    CONSTRAINT document_marks_name_check CHECK (
        name = btrim(name) AND char_length(name) BETWEEN 1 AND 80
    )
);

CREATE UNIQUE INDEX document_marks_active_name_key
    ON document_marks (company_id, kind, lower(name))
    WHERE archived_at IS NULL;

CREATE TABLE document_mark_versions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    mark_id uuid NOT NULL REFERENCES document_marks (id) ON DELETE CASCADE,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    storage_key text NOT NULL,
    checksum_sha256 text NOT NULL,
    content_type text NOT NULL,
    byte_size bigint NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT document_mark_versions_type_check CHECK (
        content_type IN ('image/png', 'image/jpeg')
    ),
    CONSTRAINT document_mark_versions_size_check CHECK (
        byte_size > 0 AND byte_size <= 2097152
    ),
    CONSTRAINT document_mark_versions_checksum_check CHECK (char_length(checksum_sha256) = 64),
    CONSTRAINT document_mark_versions_key_check CHECK (
        storage_key ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    )
);

CREATE INDEX document_mark_versions_mark_idx
    ON document_mark_versions (mark_id, created_at DESC, id DESC);

ALTER TABLE document_marks
    ADD COLUMN current_version_id uuid REFERENCES document_mark_versions (id);

ALTER TABLE accounting_settings
    ADD COLUMN default_stamp_mark_id uuid REFERENCES document_marks (id),
    ADD COLUMN default_signature_mark_id uuid REFERENCES document_marks (id),
    ADD COLUMN logo_key text NOT NULL DEFAULT 'group';

ALTER TABLE accounting_settings
    ADD CONSTRAINT accounting_settings_logo_key_check CHECK (
        logo_key IN (
            'group',
            'real-estate',
            'events',
            'advertising',
            'professional-services',
            'business-consultancy',
            'e-commerce',
            'software-solutions',
            'technology-solutions',
            'sports',
            'education-training',
            'logistics',
            'warehousing'
        )
    );

CREATE TABLE document_mark_uses (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    source_kind text NOT NULL,
    source_id uuid NOT NULL,
    stamp_version_id uuid REFERENCES document_mark_versions (id),
    signature_version_id uuid REFERENCES document_mark_versions (id),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, source_kind, source_id),
    CONSTRAINT document_mark_uses_kind_check CHECK (
        source_kind IN ('customer_invoice', 'sales_quotation', 'supplier_bill')
    )
);

GRANT SELECT, INSERT, UPDATE ON document_marks, document_mark_versions, document_mark_uses TO zoom_app;
REVOKE DELETE ON document_marks, document_mark_versions, document_mark_uses FROM zoom_app;

GRANT UPDATE (default_stamp_mark_id, default_signature_mark_id, logo_key)
    ON accounting_settings TO zoom_app;
