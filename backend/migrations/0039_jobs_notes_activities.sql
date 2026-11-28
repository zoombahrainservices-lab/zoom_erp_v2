-- Jobs for management job costing, plus internal notes and follow-up
-- activities on records.
--
-- A job groups document lines for management reporting only. It never
-- changes a posted document, journal, or balance. A draft document may name
-- a job on its header; once the document leaves draft that choice is fixed.
-- Lines of posted documents are attributed through job_allocations rows,
-- which are added and released, never edited in place, so the posted record
-- itself is untouched and every change leaves its own audit event.

CREATE TABLE jobs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    vertical_id uuid,
    code text NOT NULL,
    name text NOT NULL,
    organization_id uuid REFERENCES organizations (id),
    responsible_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    stage text NOT NULL DEFAULT 'planned',
    start_date date,
    end_date date,
    budget_revenue numeric,
    budget_cost numeric,
    notes text NOT NULL DEFAULT '',
    version bigint NOT NULL DEFAULT 1,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT jobs_vertical_fkey
        FOREIGN KEY (company_id, vertical_id) REFERENCES business_verticals (company_id, id),
    CONSTRAINT jobs_code_check CHECK (code = btrim(code) AND char_length(code) BETWEEN 1 AND 40),
    CONSTRAINT jobs_name_check CHECK (name = btrim(name) AND char_length(name) BETWEEN 1 AND 120),
    CONSTRAINT jobs_stage_check CHECK (stage IN ('planned', 'in_progress', 'done', 'cancelled')),
    CONSTRAINT jobs_dates_check CHECK (
        start_date IS NULL OR end_date IS NULL OR end_date >= start_date
    ),
    CONSTRAINT jobs_budget_check CHECK (
        (budget_revenue IS NULL OR (
            budget_revenue >= 0 AND scale(budget_revenue) <= 3
            AND budget_revenue <= 99999999999999999.999
        ))
        AND (budget_cost IS NULL OR (
            budget_cost >= 0 AND scale(budget_cost) <= 3
            AND budget_cost <= 99999999999999999.999
        ))
    ),
    CONSTRAINT jobs_notes_check CHECK (char_length(notes) <= 2000),
    CONSTRAINT jobs_version_check CHECK (version > 0)
);

CREATE UNIQUE INDEX jobs_code_key ON jobs (company_id, lower(code));
CREATE INDEX jobs_company_stage_idx ON jobs (company_id, stage, lower(code));
CREATE INDEX jobs_vertical_idx ON jobs (company_id, vertical_id);

ALTER TABLE sales_quotations
    ADD COLUMN job_id uuid,
    ADD CONSTRAINT sales_quotations_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id);

ALTER TABLE sales_invoices
    ADD COLUMN job_id uuid,
    ADD COLUMN responsible_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    ADD COLUMN service_date date,
    ADD CONSTRAINT sales_invoices_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id);

ALTER TABLE supplier_bills
    ADD COLUMN job_id uuid,
    ADD CONSTRAINT supplier_bills_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id);

ALTER TABLE direct_expenses
    ADD COLUMN job_id uuid,
    ADD CONSTRAINT direct_expenses_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id);

CREATE INDEX sales_quotations_job_idx ON sales_quotations (company_id, job_id) WHERE job_id IS NOT NULL;
CREATE INDEX sales_invoices_job_idx ON sales_invoices (company_id, job_id) WHERE job_id IS NOT NULL;
CREATE INDEX supplier_bills_job_idx ON supplier_bills (company_id, job_id) WHERE job_id IS NOT NULL;
CREATE INDEX direct_expenses_job_idx ON direct_expenses (company_id, job_id) WHERE job_id IS NOT NULL;
CREATE INDEX sales_invoices_responsible_idx
    ON sales_invoices (company_id, responsible_user_id) WHERE responsible_user_id IS NOT NULL;

-- The header job, salesperson, and service date are part of the document
-- once it is issued or posted. Later attribution uses job_allocations.
CREATE FUNCTION lock_job_after_draft() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.state <> 'draft' AND NEW.job_id IS DISTINCT FROM OLD.job_id THEN
        RAISE EXCEPTION 'job_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION lock_invoice_details_after_draft() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.state <> 'draft' AND (
        NEW.job_id IS DISTINCT FROM OLD.job_id
        OR NEW.responsible_user_id IS DISTINCT FROM OLD.responsible_user_id
        OR NEW.service_date IS DISTINCT FROM OLD.service_date
    ) THEN
        RAISE EXCEPTION 'job_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_invoices_lock_job
BEFORE UPDATE ON sales_invoices
FOR EACH ROW
EXECUTE FUNCTION lock_invoice_details_after_draft();

CREATE TRIGGER supplier_bills_lock_job
BEFORE UPDATE ON supplier_bills
FOR EACH ROW
EXECUTE FUNCTION lock_job_after_draft();

CREATE TRIGGER direct_expenses_lock_job
BEFORE UPDATE ON direct_expenses
FOR EACH ROW
EXECUTE FUNCTION lock_job_after_draft();

-- A share of one posted document line, or one line of a posted manual
-- journal, attributed to a job. Shares are percentages so the same share
-- applies to the line's net, tax, gross, and cost amounts. A released row
-- stays for history; the unique index allows one active row per line and
-- job, which also makes a repeated confirmation of a suggestion harmless.
CREATE TABLE job_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    job_id uuid NOT NULL,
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
    CONSTRAINT job_allocations_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id),
    CONSTRAINT job_allocations_kind_check CHECK (
        source_kind IN (
            'invoice_line',
            'bill_line',
            'expense_line',
            'customer_correction_line',
            'supplier_correction_line',
            'journal_line'
        )
    ),
    CONSTRAINT job_allocations_percent_check CHECK (
        percent > 0 AND percent <= 100 AND scale(percent) <= 4
    ),
    CONSTRAINT job_allocations_origin_check CHECK (origin IN ('manual', 'suggestion')),
    CONSTRAINT job_allocations_note_check CHECK (char_length(note) <= 200),
    CONSTRAINT job_allocations_release_check CHECK (
        (released_at IS NULL AND released_by IS NULL) OR released_at IS NOT NULL
    )
);

CREATE UNIQUE INDEX job_allocations_active_key
    ON job_allocations (source_kind, source_line_id, job_id)
    WHERE released_at IS NULL;
CREATE INDEX job_allocations_job_idx
    ON job_allocations (company_id, job_id) WHERE released_at IS NULL;
CREATE INDEX job_allocations_document_idx
    ON job_allocations (company_id, document_id);

-- The server locks the source document before it writes allocations. This
-- check is the last guard: the active shares of one line never exceed 100.
CREATE FUNCTION job_allocations_total_check() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.released_at IS NULL AND (
        SELECT COALESCE(SUM(percent), 0) FROM job_allocations
        WHERE source_kind = NEW.source_kind
          AND source_line_id = NEW.source_line_id
          AND released_at IS NULL
    ) > 100 THEN
        RAISE EXCEPTION 'allocation_over_line' USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER job_allocations_total_check
AFTER INSERT OR UPDATE ON job_allocations
FOR EACH ROW
EXECUTE FUNCTION job_allocations_total_check();

-- Shares and sources never change in place. Only the release columns move.
CREATE FUNCTION job_allocations_release_only() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.job_id IS DISTINCT FROM OLD.job_id
       OR NEW.source_kind IS DISTINCT FROM OLD.source_kind
       OR NEW.source_line_id IS DISTINCT FROM OLD.source_line_id
       OR NEW.document_id IS DISTINCT FROM OLD.document_id
       OR NEW.percent IS DISTINCT FROM OLD.percent
       OR NEW.origin IS DISTINCT FROM OLD.origin
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR OLD.released_at IS NOT NULL THEN
        RAISE EXCEPTION 'allocation_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER job_allocations_release_only
BEFORE UPDATE ON job_allocations
FOR EACH ROW
EXECUTE FUNCTION job_allocations_release_only();

-- A legacy operation reference that matched a job but was declined, so the
-- same suggestion is not offered again.
CREATE TABLE job_suggestion_dismissals (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    job_id uuid NOT NULL,
    document_kind text NOT NULL,
    document_id uuid NOT NULL,
    dismissed_by uuid REFERENCES users (id) ON DELETE SET NULL,
    dismissed_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (job_id, document_kind, document_id),
    CONSTRAINT job_suggestion_dismissals_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id),
    CONSTRAINT job_suggestion_dismissals_kind_check CHECK (
        document_kind IN ('sales_invoice', 'sales_quotation')
    )
);

-- Internal notes on a record. Seen only by members who can see the record.
-- Notes are never sent to a customer or supplier and are not edited.
CREATE TABLE record_notes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    record_kind text NOT NULL,
    record_id uuid NOT NULL,
    body text NOT NULL,
    author_id uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT record_notes_kind_check CHECK (
        record_kind IN (
            'sales_quotation',
            'sales_invoice',
            'customer_receipt',
            'customer_correction',
            'supplier_bill',
            'direct_expense',
            'supplier_payment',
            'supplier_correction',
            'organization',
            'job',
            'journal'
        )
    ),
    CONSTRAINT record_notes_body_check CHECK (
        char_length(btrim(body)) BETWEEN 1 AND 4000
    )
);

CREATE INDEX record_notes_record_idx
    ON record_notes (company_id, record_kind, record_id, created_at DESC, id DESC);

-- A follow-up for one person, such as calling a customer about a payment.
-- It reminds inside the application only; nothing is sent to anyone.
CREATE TABLE record_activities (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    record_kind text NOT NULL,
    record_id uuid NOT NULL,
    summary text NOT NULL,
    note text NOT NULL DEFAULT '',
    due_date date NOT NULL,
    assigned_to uuid REFERENCES users (id) ON DELETE SET NULL,
    state text NOT NULL DEFAULT 'open',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    finished_by uuid REFERENCES users (id) ON DELETE SET NULL,
    finished_at timestamptz,
    CONSTRAINT record_activities_kind_check CHECK (
        record_kind IN (
            'sales_quotation',
            'sales_invoice',
            'customer_receipt',
            'customer_correction',
            'supplier_bill',
            'direct_expense',
            'supplier_payment',
            'supplier_correction',
            'organization',
            'job',
            'journal'
        )
    ),
    CONSTRAINT record_activities_summary_check CHECK (
        char_length(btrim(summary)) BETWEEN 1 AND 200
    ),
    CONSTRAINT record_activities_note_check CHECK (char_length(note) <= 2000),
    CONSTRAINT record_activities_state_check CHECK (state IN ('open', 'done', 'cancelled')),
    CONSTRAINT record_activities_finished_check CHECK (
        (state = 'open' AND finished_at IS NULL)
        OR (state <> 'open' AND finished_at IS NOT NULL)
    )
);

CREATE INDEX record_activities_record_idx
    ON record_activities (company_id, record_kind, record_id, due_date, id);
CREATE INDEX record_activities_assigned_idx
    ON record_activities (company_id, assigned_to, due_date, id) WHERE state = 'open';

-- Job and note events join the audit history.
ALTER TABLE security_audit_events DROP CONSTRAINT security_audit_events_document_check;
ALTER TABLE security_audit_events
    ADD CONSTRAINT security_audit_events_document_check CHECK (
        (document_kind IS NULL) = (document_id IS NULL)
        AND (
            document_kind IS NULL OR document_kind IN (
                'sales_quotation',
                'sales_invoice',
                'customer_receipt',
                'customer_credit',
                'customer_charge',
                'customer_refund',
                'supplier_bill',
                'supplier_payment',
                'supplier_credit',
                'supplier_charge',
                'supplier_refund',
                'direct_expense',
                'party_opening',
                'bank_transfer',
                'job'
            )
        )
    );

REVOKE ALL ON TABLE
    jobs,
    job_allocations,
    job_suggestion_dismissals,
    record_notes,
    record_activities
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON jobs, job_allocations, record_activities TO zoom_app;
GRANT SELECT, INSERT ON job_suggestion_dismissals, record_notes TO zoom_app;
REVOKE DELETE, TRUNCATE ON jobs, job_allocations, job_suggestion_dismissals, record_notes, record_activities FROM zoom_app;

REVOKE ALL ON FUNCTION lock_job_after_draft() FROM PUBLIC;
REVOKE ALL ON FUNCTION lock_invoice_details_after_draft() FROM PUBLIC;
REVOKE ALL ON FUNCTION job_allocations_total_check() FROM PUBLIC;
REVOKE ALL ON FUNCTION job_allocations_release_only() FROM PUBLIC;
