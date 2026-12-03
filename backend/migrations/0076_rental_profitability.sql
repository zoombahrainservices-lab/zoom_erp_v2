-- A property is a business activity under Office Rent or Warehouse Rent.
-- Those two stay the broader categories. A tenant agreement stores the
-- property, and each generated invoice carries that property and the covered
-- rental period. A landlord bill is linked only by explicit shares.
-- Nothing here posts or changes a journal.

ALTER TABLE business_activities
    ADD COLUMN rental_category_id uuid;

ALTER TABLE business_activities
    ADD CONSTRAINT business_activities_rental_category_fkey
        FOREIGN KEY (company_id, rental_category_id)
        REFERENCES business_activities (company_id, id);

ALTER TABLE business_activities
    ADD CONSTRAINT business_activities_rental_category_self_check
        CHECK (rental_category_id IS NULL OR rental_category_id <> id);

CREATE INDEX business_activities_rental_category_idx
    ON business_activities (company_id, rental_category_id)
    WHERE rental_category_id IS NOT NULL;

CREATE FUNCTION business_activities_rental_category_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
    category_code text;
    category_parent uuid;
BEGIN
    IF NEW.rental_category_id IS NULL THEN
        RETURN NEW;
    END IF;
    SELECT code, rental_category_id
      INTO category_code, category_parent
      FROM business_activities
     WHERE id = NEW.rental_category_id
       AND company_id = NEW.company_id;
    IF category_code IS NULL
       OR category_code NOT IN ('OFFICE_RENT', 'WAREHOUSE_RENT')
       OR category_parent IS NOT NULL THEN
        RAISE EXCEPTION 'rental_category' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER business_activities_rental_category_guard
BEFORE INSERT OR UPDATE OF rental_category_id ON business_activities
FOR EACH ROW
EXECUTE FUNCTION business_activities_rental_category_guard();

ALTER TABLE recurring_agreements
    ADD COLUMN property_activity_id uuid;

ALTER TABLE recurring_agreements
    ADD CONSTRAINT recurring_agreements_property_fkey
        FOREIGN KEY (company_id, property_activity_id)
        REFERENCES business_activities (company_id, id);

CREATE INDEX recurring_agreements_property_idx
    ON recurring_agreements (company_id, property_activity_id)
    WHERE property_activity_id IS NOT NULL;

CREATE FUNCTION recurring_agreements_property_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
    IF NEW.property_activity_id IS NULL THEN
        RETURN NEW;
    END IF;
    IF NOT EXISTS (
        SELECT 1
          FROM business_activities
         WHERE id = NEW.property_activity_id
           AND company_id = NEW.company_id
           AND rental_category_id IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'rental_property' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER recurring_agreements_property_guard
BEFORE INSERT OR UPDATE OF property_activity_id ON recurring_agreements
FOR EACH ROW
EXECUTE FUNCTION recurring_agreements_property_guard();

ALTER TABLE sales_invoices
    ADD COLUMN rental_period date,
    ADD COLUMN rental_period_end date;

ALTER TABLE sales_invoices
    ADD CONSTRAINT sales_invoices_rental_period_check CHECK (
        (rental_period IS NULL AND rental_period_end IS NULL)
        OR (
            rental_period IS NOT NULL
            AND rental_period_end IS NOT NULL
            AND rental_period = date_trunc('month', rental_period)::date
            AND rental_period_end >= rental_period
        )
    );

CREATE INDEX sales_invoices_rental_period_idx
    ON sales_invoices (company_id, activity_id, rental_period)
    WHERE rental_period IS NOT NULL;

CREATE FUNCTION lock_invoice_rental_period() RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
    IF OLD.state <> 'draft' AND (
        NEW.rental_period IS DISTINCT FROM OLD.rental_period
        OR NEW.rental_period_end IS DISTINCT FROM OLD.rental_period_end
    ) THEN
        RAISE EXCEPTION 'classification_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sales_invoices_lock_rental_period
BEFORE UPDATE OF rental_period, rental_period_end ON sales_invoices
FOR EACH ROW
EXECUTE FUNCTION lock_invoice_rental_period();

-- Historical invoices keep their posted rows. A link records the property
-- and covered period without changing the invoice or its journal.
CREATE TABLE rental_income_links (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    invoice_id uuid NOT NULL REFERENCES sales_invoices (id) ON DELETE CASCADE,
    property_activity_id uuid NOT NULL,
    period_start date NOT NULL,
    period_end date NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    released_at timestamptz,
    released_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT rental_income_links_property_fkey
        FOREIGN KEY (company_id, property_activity_id)
        REFERENCES business_activities (company_id, id),
    CONSTRAINT rental_income_links_period_check CHECK (
        period_start = date_trunc('month', period_start)::date
        AND period_end >= period_start
    ),
    CONSTRAINT rental_income_links_release_check CHECK (
        (released_at IS NULL AND released_by IS NULL) OR released_at IS NOT NULL
    )
);

CREATE UNIQUE INDEX rental_income_links_active_key
    ON rental_income_links (invoice_id)
    WHERE released_at IS NULL;

CREATE INDEX rental_income_links_property_idx
    ON rental_income_links (company_id, property_activity_id, period_start)
    WHERE released_at IS NULL;

CREATE FUNCTION rental_income_links_release_only() RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.invoice_id IS DISTINCT FROM OLD.invoice_id
       OR NEW.property_activity_id IS DISTINCT FROM OLD.property_activity_id
       OR NEW.period_start IS DISTINCT FROM OLD.period_start
       OR NEW.period_end IS DISTINCT FROM OLD.period_end
       OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR OLD.released_at IS NOT NULL THEN
        RAISE EXCEPTION 'allocation_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER rental_income_links_release_only
BEFORE UPDATE ON rental_income_links
FOR EACH ROW
EXECUTE FUNCTION rental_income_links_release_only();

-- Shares of one bill or expense. They are amounts, not percentages, and the
-- active rows are checked in the application so they add up to the source.
CREATE TABLE rental_cost_shares (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    property_activity_id uuid NOT NULL,
    period_start date NOT NULL,
    source_kind text NOT NULL,
    source_id uuid NOT NULL,
    role text NOT NULL,
    amount numeric NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    released_at timestamptz,
    released_by uuid REFERENCES users (id) ON DELETE SET NULL,
    CONSTRAINT rental_cost_shares_property_fkey
        FOREIGN KEY (company_id, property_activity_id)
        REFERENCES business_activities (company_id, id),
    CONSTRAINT rental_cost_shares_kind_check CHECK (
        source_kind IN ('supplier_bill', 'direct_expense', 'supplier_correction')
    ),
    CONSTRAINT rental_cost_shares_role_check CHECK (
        role IN ('landlord_rent', 'other')
    ),
    CONSTRAINT rental_cost_shares_period_check CHECK (
        period_start = date_trunc('month', period_start)::date
    ),
    CONSTRAINT rental_cost_shares_amount_check CHECK (
        amount > 0 AND scale(amount) <= 3 AND amount <= 99999999999999999.999
    ),
    CONSTRAINT rental_cost_shares_release_check CHECK (
        (released_at IS NULL AND released_by IS NULL) OR released_at IS NOT NULL
    )
);

CREATE INDEX rental_cost_shares_source_idx
    ON rental_cost_shares (company_id, source_kind, source_id)
    WHERE released_at IS NULL;

CREATE INDEX rental_cost_shares_period_idx
    ON rental_cost_shares (company_id, property_activity_id, period_start)
    WHERE released_at IS NULL;

CREATE FUNCTION rental_cost_shares_release_only() RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.property_activity_id IS DISTINCT FROM OLD.property_activity_id
       OR NEW.period_start IS DISTINCT FROM OLD.period_start
       OR NEW.source_kind IS DISTINCT FROM OLD.source_kind
       OR NEW.source_id IS DISTINCT FROM OLD.source_id
       OR NEW.role IS DISTINCT FROM OLD.role
       OR NEW.amount IS DISTINCT FROM OLD.amount
       OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR OLD.released_at IS NOT NULL THEN
        RAISE EXCEPTION 'allocation_immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER rental_cost_shares_release_only
BEFORE UPDATE ON rental_cost_shares
FOR EACH ROW
EXECUTE FUNCTION rental_cost_shares_release_only();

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
            'customer_attribution', 'result_allocation',
            'organization', 'accounting_account', 'import_session', 'journal',
            'sales_proforma', 'sales_order', 'delivery_note', 'asset_sale', 'other_income',
            'physical_return', 'rental_cost_share', 'rental_income_link'
        )
    )
);

REVOKE ALL ON FUNCTION
    business_activities_rental_category_guard(),
    recurring_agreements_property_guard(),
    lock_invoice_rental_period(),
    rental_income_links_release_only(),
    rental_cost_shares_release_only()
FROM PUBLIC;

REVOKE ALL ON TABLE rental_income_links, rental_cost_shares FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON rental_income_links, rental_cost_shares TO zoom_app;
REVOKE DELETE, TRUNCATE ON rental_income_links, rental_cost_shares FROM zoom_app;
