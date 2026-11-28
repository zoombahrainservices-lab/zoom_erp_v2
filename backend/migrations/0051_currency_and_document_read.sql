-- Additive currency and document-reading tables.
-- Existing journal and document amounts are not updated. A Bahraini dinar
-- document keeps its stored amount, which is the same figure at a rate of 1.
-- A posted foreign rate is locked. A later quote cannot change it.

ALTER TABLE staff_members
    ADD COLUMN identity_confirmed boolean NOT NULL DEFAULT false;

INSERT INTO asset_document_types (
    company_id, code, name, applies_to, requires_expiry, requires_inspection,
    personal, cadence, sensitivity
)
SELECT companies.id, 'cv', 'CV', 'staff', false, false, true, 'reference', 'personal'
FROM companies
WHERE NOT EXISTS (
    SELECT 1 FROM asset_document_types existing
    WHERE existing.company_id = companies.id AND lower(existing.code) = 'cv'
);

CREATE FUNCTION seed_cv_document_type() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO asset_document_types (
        company_id, code, name, applies_to, requires_expiry, requires_inspection,
        personal, cadence, sensitivity
    )
    SELECT NEW.id, 'cv', 'CV', 'staff', false, false, true, 'reference', 'personal'
    WHERE NOT EXISTS (
        SELECT 1 FROM asset_document_types existing
        WHERE existing.company_id = NEW.id AND lower(existing.code) = 'cv'
    );
    RETURN NEW;
END;
$$;

CREATE TRIGGER companies_seed_cv
AFTER INSERT ON companies
FOR EACH ROW
EXECUTE FUNCTION seed_cv_document_type();

CREATE TABLE document_currencies (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    document_kind text NOT NULL,
    document_id uuid NOT NULL,
    currency_code text NOT NULL,
    accounting_rate numeric(24, 12) NOT NULL,
    vat_rate numeric(24, 12) NOT NULL,
    rate_date date NOT NULL,
    rate_source text NOT NULL,
    rate_note text NOT NULL,
    supply_date date NOT NULL,
    tax_point_date date NOT NULL,
    foreign_subtotal numeric(24, 4) NOT NULL,
    foreign_discount numeric(24, 4) NOT NULL,
    foreign_tax numeric(24, 4) NOT NULL,
    foreign_total numeric(24, 4) NOT NULL,
    rates_locked boolean NOT NULL DEFAULT false,
    PRIMARY KEY (document_kind, document_id),
    CONSTRAINT document_currencies_kind_check CHECK (
        document_kind IN (
            'sales_quotation', 'sales_invoice', 'supplier_bill', 'direct_expense',
            'customer_correction', 'supplier_correction'
        )
    ),
    CONSTRAINT document_currencies_code_check CHECK (currency_code ~ '^[A-Z]{3}$'),
    CONSTRAINT document_currencies_rate_check CHECK (
        accounting_rate > 0 AND vat_rate > 0
        AND scale(accounting_rate) <= 12 AND scale(vat_rate) <= 12
        AND (
            (currency_code = 'BHD' AND accounting_rate = 1 AND vat_rate = 1)
            OR currency_code <> 'BHD'
        )
    ),
    CONSTRAINT document_currencies_note_check CHECK (
        char_length(rate_source) BETWEEN 3 AND 200
        AND char_length(rate_note) BETWEEN 3 AND 200
    )
);

CREATE TABLE document_currency_lines (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    document_kind text NOT NULL,
    document_id uuid NOT NULL,
    line_number integer NOT NULL,
    foreign_quantity numeric(24, 4) NOT NULL,
    foreign_unit_price numeric(24, 4) NOT NULL,
    foreign_discount_kind text NOT NULL,
    foreign_discount_value numeric(24, 4) NOT NULL,
    foreign_net numeric(24, 4) NOT NULL,
    foreign_tax numeric(24, 4) NOT NULL,
    PRIMARY KEY (document_kind, document_id, line_number),
    FOREIGN KEY (document_kind, document_id)
        REFERENCES document_currencies (document_kind, document_id) ON DELETE CASCADE,
    CONSTRAINT document_currency_lines_kind_check CHECK (
        foreign_discount_kind IN ('percent', 'amount')
    )
);

CREATE FUNCTION document_currencies_lock() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.rates_locked THEN
            RAISE EXCEPTION 'posted_currency_locked' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF OLD.rates_locked AND (
        NEW.currency_code IS DISTINCT FROM OLD.currency_code
        OR NEW.accounting_rate IS DISTINCT FROM OLD.accounting_rate
        OR NEW.vat_rate IS DISTINCT FROM OLD.vat_rate
        OR NEW.rate_date IS DISTINCT FROM OLD.rate_date
        OR NEW.foreign_total IS DISTINCT FROM OLD.foreign_total
        OR NEW.foreign_tax IS DISTINCT FROM OLD.foreign_tax
        OR NEW.tax_point_date IS DISTINCT FROM OLD.tax_point_date
    ) THEN
        RAISE EXCEPTION 'posted_currency_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER document_currencies_lock
BEFORE UPDATE OR DELETE ON document_currencies
FOR EACH ROW
EXECUTE FUNCTION document_currencies_lock();

CREATE FUNCTION document_currency_lines_lock() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    locked boolean;
BEGIN
    IF TG_OP = 'DELETE' THEN
        SELECT rates_locked INTO locked
        FROM document_currencies
        WHERE document_kind = OLD.document_kind AND document_id = OLD.document_id;
        IF locked THEN
            RAISE EXCEPTION 'posted_currency_locked' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    SELECT rates_locked INTO locked
    FROM document_currencies
    WHERE document_kind = NEW.document_kind AND document_id = NEW.document_id;
    IF locked THEN
        RAISE EXCEPTION 'posted_currency_locked' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER document_currency_lines_lock
BEFORE INSERT OR UPDATE OR DELETE ON document_currency_lines
FOR EACH ROW
EXECUTE FUNCTION document_currency_lines_lock();

CREATE TABLE settlement_slices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    document_kind text NOT NULL,
    document_id uuid NOT NULL,
    allocation_kind text NOT NULL,
    allocation_id uuid NOT NULL,
    foreign_amount numeric(24, 4) NOT NULL,
    carrying_amount numeric(20, 3) NOT NULL,
    cash_amount numeric(20, 3),
    settlement_rate numeric(24, 12),
    settlement_rate_date date,
    settlement_rate_source text NOT NULL DEFAULT '',
    settlement_rate_note text NOT NULL DEFAULT '',
    released_on date,
    UNIQUE (allocation_kind, allocation_id),
    CONSTRAINT settlement_slices_positive_check CHECK (
        foreign_amount > 0 AND carrying_amount > 0
        AND (cash_amount IS NULL OR cash_amount > 0)
        AND (settlement_rate IS NULL OR settlement_rate > 0)
    )
);

CREATE INDEX settlement_slices_document_idx
    ON settlement_slices (document_kind, document_id)
    WHERE released_on IS NULL;

CREATE FUNCTION release_receipt_slice() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.release_date IS NOT NULL AND OLD.release_date IS NULL THEN
        UPDATE settlement_slices
        SET released_on = NEW.release_date
        WHERE allocation_kind = 'customer_receipt' AND allocation_id = NEW.id AND released_on IS NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER receipt_allocations_release_slice
AFTER UPDATE OF release_date ON receipt_allocations
FOR EACH ROW
EXECUTE FUNCTION release_receipt_slice();

CREATE FUNCTION release_supplier_slice() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.release_date IS NOT NULL AND OLD.release_date IS NULL THEN
        UPDATE settlement_slices
        SET released_on = NEW.release_date
        WHERE allocation_kind = 'supplier_payment' AND allocation_id = NEW.id AND released_on IS NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_allocations_release_slice
AFTER UPDATE OF release_date ON supplier_payment_allocations
FOR EACH ROW
EXECUTE FUNCTION release_supplier_slice();

CREATE FUNCTION release_customer_credit_slice() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.release_date IS NOT NULL AND OLD.release_date IS NULL THEN
        UPDATE settlement_slices
        SET released_on = NEW.release_date
        WHERE allocation_kind = 'customer_credit' AND allocation_id = NEW.id AND released_on IS NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_credit_release_slice
AFTER UPDATE OF release_date ON customer_credit_allocations
FOR EACH ROW
EXECUTE FUNCTION release_customer_credit_slice();

CREATE FUNCTION release_supplier_credit_slice() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.release_date IS NOT NULL AND OLD.release_date IS NULL THEN
        UPDATE settlement_slices
        SET released_on = NEW.release_date
        WHERE allocation_kind = 'supplier_credit' AND allocation_id = NEW.id AND released_on IS NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER supplier_credit_release_slice
AFTER UPDATE OF release_date ON supplier_credit_allocations
FOR EACH ROW
EXECUTE FUNCTION release_supplier_credit_slice();

ALTER TABLE customer_receipts
    ADD COLUMN bhd_paid numeric(20, 3),
    ADD COLUMN fx_journal_id uuid REFERENCES journals (id);

ALTER TABLE customer_receipts
    ADD CONSTRAINT customer_receipts_bhd_paid_check CHECK (
        bhd_paid IS NULL OR (bhd_paid > 0 AND scale(bhd_paid) <= 3)
    );

ALTER TABLE supplier_payments
    ADD COLUMN bhd_paid numeric(20, 3),
    ADD COLUMN fx_journal_id uuid REFERENCES journals (id);

ALTER TABLE supplier_payments
    ADD CONSTRAINT supplier_payments_bhd_paid_check CHECK (
        bhd_paid IS NULL OR (bhd_paid > 0 AND scale(bhd_paid) <= 3)
    );

CREATE TABLE company_fx_accounts (
    company_id uuid PRIMARY KEY REFERENCES companies (id) ON DELETE CASCADE,
    gain_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    loss_account_id uuid NOT NULL REFERENCES accounting_accounts (id),
    CONSTRAINT company_fx_accounts_distinct_check CHECK (gain_account_id <> loss_account_id)
);

CREATE TABLE exchange_rate_quotes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    currency_code text NOT NULL,
    rate_date date NOT NULL,
    source_name text NOT NULL,
    bhd_per_unit numeric(24, 12) NOT NULL,
    source_note text NOT NULL,
    coverage_note text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, currency_code, rate_date, source_name),
    CONSTRAINT exchange_rate_quotes_check CHECK (
        currency_code ~ '^[A-Z]{3}$'
        AND currency_code <> 'BHD'
        AND bhd_per_unit > 0
        AND scale(bhd_per_unit) <= 12
        AND char_length(source_name) BETWEEN 3 AND 200
        AND char_length(source_note) BETWEEN 3 AND 200
        AND char_length(coverage_note) BETWEEN 3 AND 300
    )
);

CREATE TABLE import_currency_mappings (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    source_label text NOT NULL,
    currency_code text NOT NULL,
    confirmed boolean NOT NULL DEFAULT false,
    PRIMARY KEY (company_id, source_label),
    CONSTRAINT import_currency_mappings_check CHECK (
        char_length(source_label) BETWEEN 1 AND 40
        AND currency_code ~ '^[A-Z]{3}$'
    )
);

CREATE TABLE document_readings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    checksum_sha256 text NOT NULL,
    detected_kind text NOT NULL,
    expected_kind text NOT NULL DEFAULT '',
    file_name text NOT NULL DEFAULT '',
    extracted_text text NOT NULL,
    draft jsonb NOT NULL,
    message text NOT NULL,
    accepted boolean NOT NULL,
    attachment_id uuid,
    document_id uuid,
    corrected_kind text,
    corrected_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT document_readings_text_check CHECK (char_length(extracted_text) <= 200000)
);

CREATE INDEX document_readings_checksum_idx
    ON document_readings (company_id, checksum_sha256);

CREATE TABLE document_field_mappings (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    kind text NOT NULL,
    source_label text NOT NULL,
    target_field text NOT NULL,
    confirmed boolean NOT NULL DEFAULT false,
    PRIMARY KEY (company_id, kind, source_label)
);

-- The dinar path is the original formula. A foreign issue installs
-- pg_temp.zoom_fx_lines in the same transaction and sets zoom.currency_code.
-- Each matching row is consumed once, in line order, so two lines that share
-- a rounded dinar price still keep their own amounts.
CREATE OR REPLACE FUNCTION sales_line_amounts(
    p_quantity numeric,
    p_unit_price numeric,
    p_discount_kind text,
    p_discount_value numeric,
    p_tax_rate numeric
) RETURNS TABLE (
    extended_amount numeric,
    discount_amount numeric,
    net_amount numeric,
    tax_amount numeric,
    line_total numeric
)
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    v_extended numeric;
    v_discount numeric;
    v_net numeric;
    v_tax numeric;
    v_total numeric;
    v_id integer;
    v_currency text;
    v_found_extended numeric;
    v_found_discount numeric;
    v_found_net numeric;
    v_found_tax numeric;
    v_found_total numeric;
BEGIN
    v_extended := round(p_quantity * p_unit_price, 3);
    IF p_discount_kind = 'percent' THEN
        v_discount := round(v_extended * p_discount_value * 0.01, 3);
    ELSIF p_discount_kind = 'amount' THEN
        v_discount := p_discount_value;
    ELSE
        v_discount := NULL;
    END IF;
    v_net := v_extended - v_discount;
    v_tax := round(v_net * p_tax_rate * 0.01, 3);
    v_total := v_net + v_tax;

    v_currency := current_setting('zoom.currency_code', true);
    IF v_currency IS NOT NULL
       AND v_currency <> ''
       AND v_currency <> 'BHD'
       AND to_regclass('pg_temp.zoom_fx_lines') IS NOT NULL
    THEN
        SELECT fx.id, fx.extended_amount, fx.discount_amount, fx.net_amount, fx.tax_amount, fx.line_total
          INTO v_id, v_found_extended, v_found_discount, v_found_net, v_found_tax, v_found_total
          FROM pg_temp.zoom_fx_lines AS fx
         WHERE fx.quantity = p_quantity
           AND fx.unit_price = p_unit_price
           AND fx.discount_kind = p_discount_kind
           AND fx.discount_value = p_discount_value
           AND fx.tax_rate = p_tax_rate
           AND NOT fx.consumed
         ORDER BY fx.line_number
         LIMIT 1;
        IF FOUND THEN
            v_extended := v_found_extended;
            v_discount := v_found_discount;
            v_net := v_found_net;
            v_tax := v_found_tax;
            v_total := v_found_total;
            UPDATE pg_temp.zoom_fx_lines SET consumed = true WHERE id = v_id;
        END IF;
    END IF;

    extended_amount := v_extended;
    discount_amount := v_discount;
    net_amount := v_net;
    tax_amount := v_tax;
    line_total := v_total;
    RETURN NEXT;
END;
$$;

CREATE FUNCTION record_receipt_settlement(
    p_company uuid,
    p_receipt uuid,
    p_bhd_paid numeric,
    p_fx_journal uuid
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE customer_receipts
    SET bhd_paid = p_bhd_paid,
        fx_journal_id = p_fx_journal
    WHERE id = p_receipt AND company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
END;
$$;

CREATE FUNCTION record_payment_settlement(
    p_company uuid,
    p_payment uuid,
    p_bhd_paid numeric,
    p_fx_journal uuid
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE supplier_payments
    SET bhd_paid = p_bhd_paid,
        fx_journal_id = p_fx_journal
    WHERE id = p_payment AND company_id = p_company;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not_found' USING ERRCODE = 'P0002';
    END IF;
END;
$$;

CREATE FUNCTION post_exchange_difference_as_session(
    p_company uuid,
    p_token_hash bytea,
    p_key text,
    p_date date,
    p_cash uuid,
    p_gain uuid,
    p_loss uuid,
    p_difference numeric,
    p_description text,
    p_vertical uuid
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor uuid;
    v_journal uuid;
    v_version bigint;
    v_amount numeric;
BEGIN
    IF p_difference = 0 OR scale(p_difference) > 3 OR p_key IS NULL OR char_length(p_key) < 8 THEN
        RAISE EXCEPTION 'amount_invalid' USING ERRCODE = '23514';
    END IF;
    v_actor := public.actor_for_scope(p_token_hash, p_company, 'write_journals', p_vertical);
    v_amount := abs(p_difference);
    INSERT INTO journals (
        company_id, accounting_date, description, reference, state, created_by, vertical_id
    ) VALUES (
        p_company, p_date, left(p_description, 200), left('FX', 40), 'draft', v_actor, p_vertical
    ) RETURNING id, version INTO v_journal, v_version;
    IF p_difference > 0 THEN
        INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
        VALUES
            (v_journal, 1, p_cash, 'Exchange gain', v_amount, 0),
            (v_journal, 2, p_gain, 'Exchange gain', 0, v_amount);
    ELSE
        INSERT INTO journal_lines (journal_id, line_number, account_id, description, debit, credit)
        VALUES
            (v_journal, 1, p_loss, 'Exchange loss', v_amount, 0),
            (v_journal, 2, p_cash, 'Exchange loss', 0, v_amount);
    END IF;
    PERFORM post_journal(p_company, v_journal, v_actor, p_key, v_version);
    RETURN v_journal;
END;
$$;

REVOKE ALL ON FUNCTION record_receipt_settlement(uuid, uuid, numeric, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION record_payment_settlement(uuid, uuid, numeric, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION post_exchange_difference_as_session(uuid, bytea, text, date, uuid, uuid, uuid, numeric, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION record_receipt_settlement(uuid, uuid, numeric, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION record_payment_settlement(uuid, uuid, numeric, uuid) TO zoom_app;
GRANT EXECUTE ON FUNCTION post_exchange_difference_as_session(uuid, bytea, text, date, uuid, uuid, uuid, numeric, text, uuid) TO zoom_app;

REVOKE ALL ON TABLE
    document_currencies,
    document_currency_lines,
    settlement_slices,
    company_fx_accounts,
    exchange_rate_quotes,
    import_currency_mappings,
    document_readings,
    document_field_mappings
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE, DELETE ON
    document_currencies,
    document_currency_lines,
    settlement_slices,
    company_fx_accounts,
    exchange_rate_quotes,
    import_currency_mappings,
    document_readings,
    document_field_mappings
TO zoom_app;
