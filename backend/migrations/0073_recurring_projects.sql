-- A recurring project is one rental agreement. It keeps one project number
-- for the whole term. Each billing period gets its own sales invoice.
-- A logistics shipment keeps the one-customer-invoice limit. Other projects
-- do not. Draft creation does not post income.

ALTER TABLE jobs
    ADD COLUMN kind text NOT NULL DEFAULT 'standard';

ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (
        kind IN ('standard', 'logistics_shipment', 'recurring')
    );

CREATE TABLE recurring_agreements (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    job_id uuid NOT NULL,
    unit_label text NOT NULL,
    rent_amount numeric NOT NULL,
    currency_code text NOT NULL,
    tax_code_id uuid NOT NULL REFERENCES tax_codes (id),
    revenue_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    frequency text NOT NULL,
    anchor_day smallint NOT NULL,
    first_billing_date date NOT NULL,
    due_days integer NOT NULL,
    contract_end date,
    status text NOT NULL DEFAULT 'active',
    ended_on date,
    accounting_rate text,
    vat_rate text,
    rate_date date,
    rate_source text NOT NULL DEFAULT '',
    rate_note text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (company_id, job_id),
    CONSTRAINT recurring_agreements_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id) ON DELETE CASCADE,
    CONSTRAINT recurring_agreements_unit_check CHECK (
        unit_label = btrim(unit_label) AND char_length(unit_label) BETWEEN 1 AND 120
    ),
    CONSTRAINT recurring_agreements_rent_check CHECK (
        rent_amount > 0 AND scale(rent_amount) <= 3
        AND rent_amount <= 99999999999999999.999
    ),
    CONSTRAINT recurring_agreements_currency_check CHECK (
        currency_code = upper(btrim(currency_code)) AND char_length(currency_code) = 3
    ),
    CONSTRAINT recurring_agreements_frequency_check CHECK (
        frequency IN ('monthly', 'quarterly', 'yearly')
    ),
    CONSTRAINT recurring_agreements_anchor_check CHECK (anchor_day BETWEEN 1 AND 31),
    CONSTRAINT recurring_agreements_due_check CHECK (due_days BETWEEN 0 AND 365),
    CONSTRAINT recurring_agreements_term_check CHECK (
        contract_end IS NULL OR contract_end >= first_billing_date
    ),
    CONSTRAINT recurring_agreements_status_check CHECK (
        (status = 'active' AND ended_on IS NULL)
        OR (status = 'ended' AND ended_on IS NOT NULL)
    ),
    CONSTRAINT recurring_agreements_rate_check CHECK (
        (
            currency_code = 'BHD'
            AND accounting_rate IS NULL
            AND vat_rate IS NULL
            AND rate_date IS NULL
            AND rate_source = ''
        )
        OR (
            currency_code <> 'BHD'
            AND accounting_rate IS NOT NULL
            AND char_length(btrim(accounting_rate)) BETWEEN 1 AND 40
            AND rate_date IS NOT NULL
            AND char_length(btrim(rate_source)) BETWEEN 1 AND 80
        )
    ),
    CONSTRAINT recurring_agreements_rate_note_check CHECK (
        char_length(rate_note) <= 200
        AND (vat_rate IS NULL OR char_length(btrim(vat_rate)) BETWEEN 1 AND 40)
    )
);

CREATE TABLE recurring_billing_periods (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    job_id uuid NOT NULL,
    period_date date NOT NULL,
    due_date date NOT NULL,
    invoice_id uuid NOT NULL REFERENCES sales_invoices (id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT recurring_billing_periods_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id) ON DELETE CASCADE,
    CONSTRAINT recurring_billing_periods_due_check CHECK (due_date >= period_date)
);

CREATE UNIQUE INDEX recurring_billing_periods_period_key
    ON recurring_billing_periods (company_id, job_id, period_date);

CREATE UNIQUE INDEX recurring_billing_periods_invoice_key
    ON recurring_billing_periods (invoice_id);

-- One customer invoice on a logistics shipment, and one invoice per billing
-- date on a recurring agreement. The unique period row stops the scheduler
-- from inserting the same period twice; this trigger covers a later link.
CREATE FUNCTION enforce_project_invoice_rule() RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
    target_company uuid;
    target_job uuid;
    target_invoice uuid;
    target_date date;
    job_kind text;
BEGIN
    IF TG_TABLE_NAME = 'sales_invoices' THEN
        IF NEW.job_id IS NULL OR NEW.state = 'cancelled' THEN
            RETURN NEW;
        END IF;
        target_company := NEW.company_id;
        target_job := NEW.job_id;
        target_invoice := NEW.id;
        target_date := NEW.invoice_date;
    ELSIF TG_TABLE_NAME = 'job_allocations' THEN
        IF NEW.released_at IS NOT NULL OR NEW.source_kind IS DISTINCT FROM 'invoice_line' THEN
            RETURN NEW;
        END IF;
        target_company := NEW.company_id;
        target_job := NEW.job_id;
        SELECT line.invoice_id, invoice.invoice_date
          INTO target_invoice, target_date
          FROM sales_invoice_lines AS line
          JOIN sales_invoices AS invoice ON invoice.id = line.invoice_id
         WHERE line.id = NEW.source_line_id;
        IF target_invoice IS NULL THEN
            RETURN NEW;
        END IF;
    ELSE
        RETURN NEW;
    END IF;

    SELECT kind INTO job_kind
      FROM jobs
     WHERE id = target_job AND company_id = target_company;

    IF job_kind = 'logistics_shipment' AND EXISTS (
        SELECT 1
          FROM sales_invoices AS other
         WHERE other.company_id = target_company
           AND other.id <> target_invoice
           AND other.state <> 'cancelled'
           AND (
                other.job_id = target_job
                OR EXISTS (
                    SELECT 1
                      FROM job_allocations AS share
                      JOIN sales_invoice_lines AS line ON line.id = share.source_line_id
                     WHERE share.company_id = target_company
                       AND share.job_id = target_job
                       AND share.released_at IS NULL
                       AND share.source_kind = 'invoice_line'
                       AND line.invoice_id = other.id
                )
           )
    ) THEN
        RAISE EXCEPTION 'one_customer_invoice' USING ERRCODE = '23514';
    END IF;

    IF job_kind = 'recurring' AND EXISTS (
        SELECT 1
          FROM sales_invoices AS other
         WHERE other.company_id = target_company
           AND other.id <> target_invoice
           AND other.state <> 'cancelled'
           AND other.invoice_date = target_date
           AND (
                other.job_id = target_job
                OR EXISTS (
                    SELECT 1
                      FROM job_allocations AS share
                      JOIN sales_invoice_lines AS line ON line.id = share.source_line_id
                     WHERE share.company_id = target_company
                       AND share.job_id = target_job
                       AND share.released_at IS NULL
                       AND share.source_kind = 'invoice_line'
                       AND line.invoice_id = other.id
                )
           )
    ) THEN
        RAISE EXCEPTION 'one_invoice_per_period' USING ERRCODE = '23514';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_invoices_project_invoice_rule
BEFORE INSERT OR UPDATE OF job_id, invoice_date, state ON sales_invoices
FOR EACH ROW
EXECUTE FUNCTION enforce_project_invoice_rule();

CREATE TRIGGER job_allocations_project_invoice_rule
BEFORE INSERT OR UPDATE OF job_id, source_kind, source_line_id, released_at
ON job_allocations
FOR EACH ROW
EXECUTE FUNCTION enforce_project_invoice_rule();

ALTER TABLE company_obligations
    ADD COLUMN linked_invoice_id uuid,
    ADD COLUMN job_id uuid;

ALTER TABLE company_obligations
    ADD CONSTRAINT company_obligations_invoice_fkey
        FOREIGN KEY (linked_invoice_id) REFERENCES sales_invoices (id) ON DELETE CASCADE,
    ADD CONSTRAINT company_obligations_job_fkey
        FOREIGN KEY (company_id, job_id) REFERENCES jobs (company_id, id) ON DELETE CASCADE;

ALTER TABLE company_obligations DROP CONSTRAINT company_obligations_kind_check;
ALTER TABLE company_obligations
    ADD CONSTRAINT company_obligations_kind_check CHECK (
        kind IN (
            'ewa', 'cpr', 'passport', 'rp', 'visa', 'insurance',
            'lmra', 'gosi', 'echannel', 'staff_contract', 'expense', 'rent', 'other'
        )
    );

ALTER TABLE company_obligations DROP CONSTRAINT company_obligations_role_check;
ALTER TABLE company_obligations
    ADD CONSTRAINT company_obligations_role_check CHECK (
        reminder_role IN ('reminder', 'check', 'payment', 'review', 'renewal')
    );

CREATE INDEX company_obligations_invoice_idx
    ON company_obligations (company_id, linked_invoice_id)
    WHERE linked_invoice_id IS NOT NULL;

CREATE INDEX company_obligations_job_idx
    ON company_obligations (company_id, job_id)
    WHERE job_id IS NOT NULL;

REVOKE ALL ON FUNCTION enforce_project_invoice_rule() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION enforce_project_invoice_rule() TO zoom_app;

REVOKE ALL ON TABLE recurring_agreements, recurring_billing_periods FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON recurring_agreements, recurring_billing_periods TO zoom_app;
REVOKE DELETE, TRUNCATE ON recurring_agreements, recurring_billing_periods FROM zoom_app;
