-- Joint allocations name the activity, customer, and project that share one
-- amount. Independent activity, customer, and job shares stay as they were.
-- They are not multiplied into a combined amount.

CREATE TABLE result_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    activity_id uuid,
    organization_id uuid,
    job_id uuid,
    source_kind text NOT NULL,
    source_line_id uuid NOT NULL,
    document_id uuid NOT NULL,
    percent numeric NOT NULL,
    origin text NOT NULL DEFAULT 'explicit',
    note text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    released_at timestamptz,
    released_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT result_allocations_activity_fkey
        FOREIGN KEY (company_id, activity_id) REFERENCES business_activities (company_id, id),
    CONSTRAINT result_allocations_customer_fkey
        FOREIGN KEY (company_id, organization_id) REFERENCES organizations (company_id, id),
    CONSTRAINT result_allocations_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id),
    CONSTRAINT result_allocations_kind_check CHECK (
        source_kind IN (
            'invoice_line', 'bill_line', 'expense_line',
            'customer_correction_line', 'supplier_correction_line', 'journal_line'
        )
    ),
    CONSTRAINT result_allocations_target_check CHECK (
        activity_id IS NOT NULL OR organization_id IS NOT NULL OR job_id IS NOT NULL
    ),
    CONSTRAINT result_allocations_percent_check CHECK (
        percent > 0 AND percent <= 100 AND scale(percent) <= 4
    ),
    CONSTRAINT result_allocations_origin_check CHECK (origin IN ('explicit', 'derived')),
    CONSTRAINT result_allocations_note_check CHECK (char_length(note) <= 200),
    CONSTRAINT result_allocations_release_check CHECK (
        (released_at IS NULL AND released_by IS NULL) OR released_at IS NOT NULL
    )
);

CREATE UNIQUE INDEX result_allocations_active_key
    ON result_allocations (source_kind, source_line_id, activity_id, organization_id, job_id)
    NULLS NOT DISTINCT
    WHERE released_at IS NULL;
CREATE INDEX result_allocations_document_idx
    ON result_allocations (company_id, document_id);

CREATE TABLE result_allocation_heads (
    source_kind text NOT NULL,
    source_line_id uuid NOT NULL,
    version bigint NOT NULL DEFAULT 0,
    PRIMARY KEY (source_kind, source_line_id)
);

CREATE TABLE result_allocation_submissions (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    idempotency_key text NOT NULL,
    source_kind text NOT NULL,
    source_line_id uuid NOT NULL,
    response jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, idempotency_key),
    CONSTRAINT result_allocation_submissions_key_check CHECK (
        char_length(idempotency_key) BETWEEN 1 AND 80
    )
);

CREATE FUNCTION result_allocations_total_check() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.released_at IS NULL AND (
        SELECT COALESCE(SUM(percent), 0) FROM result_allocations
        WHERE source_kind = NEW.source_kind
          AND source_line_id = NEW.source_line_id
          AND released_at IS NULL
    ) > 100 THEN
        RAISE EXCEPTION 'allocation_over_line' USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER result_allocations_total_check
AFTER INSERT OR UPDATE ON result_allocations
FOR EACH ROW
EXECUTE FUNCTION result_allocations_total_check();

CREATE FUNCTION result_allocations_release_only() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.activity_id IS DISTINCT FROM OLD.activity_id
       OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
       OR NEW.job_id IS DISTINCT FROM OLD.job_id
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

CREATE TRIGGER result_allocations_release_only
BEFORE UPDATE ON result_allocations
FOR EACH ROW
EXECUTE FUNCTION result_allocations_release_only();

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
            'business_activity', 'reporting_group', 'activity_allocation',
            'customer_attribution', 'result_allocation'
        )
    )
);

REVOKE ALL ON TABLE
    result_allocations,
    result_allocation_heads,
    result_allocation_submissions
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON
    result_allocations,
    result_allocation_heads,
    result_allocation_submissions
TO zoom_app;

REVOKE DELETE, TRUNCATE ON
    result_allocations,
    result_allocation_heads,
    result_allocation_submissions
FROM zoom_app;

REVOKE ALL ON FUNCTION
    result_allocations_total_check(),
    result_allocations_release_only()
FROM PUBLIC;
