-- Posted rates stay locked for the application role. The migration role may
-- remove a company and its history. It still cannot change a locked rate.

CREATE OR REPLACE FUNCTION document_currencies_lock() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.rates_locked AND current_user <> 'zoom_migrator' THEN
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

CREATE OR REPLACE FUNCTION document_currency_lines_lock() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    locked boolean;
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF current_user = 'zoom_migrator' THEN
            RETURN OLD;
        END IF;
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
