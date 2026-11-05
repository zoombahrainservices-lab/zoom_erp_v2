-- Managed files for documents that already exist.
-- Older rows keep their bytea in this table (storage_mode = database).
-- Nothing here reads a filesystem path out of an old row. Copying those
-- bytes into the application directory is a separate, explicit import.
-- A failed upload is not a row. Staging files live outside this table.
-- Posted evidence is archived or superseded. This migration does not
-- delete attachment rows or choose a statutory retention period.

ALTER TABLE document_attachments DROP CONSTRAINT document_attachments_kind_check;
ALTER TABLE document_attachments DROP CONSTRAINT document_attachments_type_check;
ALTER TABLE document_attachments DROP CONSTRAINT document_attachments_size_check;

ALTER TABLE document_attachments
    ALTER COLUMN content DROP NOT NULL,
    ALTER COLUMN byte_size TYPE bigint;

ALTER TABLE document_attachments
    ADD COLUMN storage_key text,
    ADD COLUMN checksum_sha256 text,
    ADD COLUMN category text NOT NULL DEFAULT 'supporting',
    ADD COLUMN description text,
    ADD COLUMN review_status text NOT NULL DEFAULT 'not_required',
    ADD COLUMN reviewed_by uuid REFERENCES users (id) ON DELETE SET NULL,
    ADD COLUMN reviewed_at timestamptz,
    ADD COLUMN review_note text,
    ADD COLUMN availability text NOT NULL DEFAULT 'available',
    ADD COLUMN replaced_by uuid,
    ADD COLUMN linked_receipt_id uuid REFERENCES customer_receipts (id) ON DELETE SET NULL,
    ADD COLUMN storage_mode text NOT NULL DEFAULT 'database';

ALTER TABLE document_attachments
    ADD CONSTRAINT document_attachments_kind_check CHECK (
        source_kind IN (
            'supplier_bill',
            'direct_expense',
            'supplier_payment',
            'customer_invoice',
            'customer_receipt'
        )
    ),
    ADD CONSTRAINT document_attachments_type_check CHECK (
        content_type IN ('application/pdf', 'image/jpeg', 'image/png', 'image/webp')
    ),
    ADD CONSTRAINT document_attachments_size_check CHECK (
        byte_size > 0
        AND byte_size <= 20971520
        AND (content IS NULL OR octet_length(content) = byte_size)
    ),
    ADD CONSTRAINT document_attachments_storage_check CHECK (
        (
            storage_mode = 'database'
            AND content IS NOT NULL
            AND storage_key IS NULL
            AND checksum_sha256 IS NULL
        )
        OR (
            storage_mode = 'filesystem'
            AND content IS NULL
            AND storage_key IS NOT NULL
            AND checksum_sha256 IS NOT NULL
            AND char_length(checksum_sha256) = 64
            AND storage_key ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        )
    ),
    ADD CONSTRAINT document_attachments_storage_mode_check CHECK (
        storage_mode IN ('database', 'filesystem')
    ),
    ADD CONSTRAINT document_attachments_category_check CHECK (
        (
            category = 'payment_proof'
            AND source_kind = 'customer_invoice'
        )
        OR (
            category = 'supplier_receipt'
            AND source_kind IN ('supplier_bill', 'direct_expense', 'supplier_payment')
        )
        OR category IN ('supporting', 'other')
    ),
    ADD CONSTRAINT document_attachments_review_status_check CHECK (
        review_status IN ('not_required', 'pending', 'reviewed', 'rejected')
    ),
    ADD CONSTRAINT document_attachments_review_check CHECK (
        (
            review_status IN ('reviewed', 'rejected')
            AND reviewed_at IS NOT NULL
        )
        OR (
            review_status IN ('not_required', 'pending')
            AND reviewed_at IS NULL
            AND reviewed_by IS NULL
        )
    ),
    ADD CONSTRAINT document_attachments_availability_check CHECK (
        availability IN ('available', 'archived', 'superseded')
    ),
    ADD CONSTRAINT document_attachments_description_check CHECK (
        description IS NULL OR char_length(description) BETWEEN 1 AND 200
    ),
    ADD CONSTRAINT document_attachments_review_note_check CHECK (
        review_note IS NULL OR char_length(review_note) BETWEEN 1 AND 200
    ),
    ADD CONSTRAINT document_attachments_link_check CHECK (
        linked_receipt_id IS NULL
        OR (source_kind = 'customer_invoice' AND category = 'payment_proof')
    );

CREATE UNIQUE INDEX document_attachments_active_checksum_idx
    ON document_attachments (company_id, source_kind, source_id, checksum_sha256)
    WHERE availability = 'available' AND checksum_sha256 IS NOT NULL;

CREATE INDEX document_attachments_receipt_idx
    ON document_attachments (company_id, linked_receipt_id)
    WHERE linked_receipt_id IS NOT NULL;

REVOKE DELETE ON document_attachments FROM zoom_app;
