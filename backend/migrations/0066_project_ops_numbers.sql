-- Project numbers use the reserved OPS series. The display format stays the
-- active reference format (group or vertical, year, and at least six digits).
-- Existing job codes such as t123 and MIT-001 are not rewritten.

UPDATE reference_document_types
SET implemented = true,
    allocation_event = 'Successful creation of the project. A code already stored on a project is not replaced.'
WHERE legacy_kind = 'future_operation'
  AND code = 'OPS';

CREATE TABLE job_create_keys (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    idempotency_key text NOT NULL,
    request_fingerprint text NOT NULL,
    job_id uuid NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, idempotency_key),
    CONSTRAINT job_create_keys_key_check CHECK (char_length(idempotency_key) BETWEEN 8 AND 80),
    CONSTRAINT job_create_keys_fingerprint_check CHECK (char_length(request_fingerprint) BETWEEN 1 AND 4000)
);

GRANT SELECT, INSERT ON job_create_keys TO zoom_app;
REVOKE UPDATE, DELETE, TRUNCATE ON job_create_keys FROM zoom_app;
