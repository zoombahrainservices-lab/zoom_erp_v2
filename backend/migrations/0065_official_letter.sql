-- Official letters are a company filing type. Existing document types are left
-- on the records that already use them.

CREATE OR REPLACE FUNCTION seed_filing_document_types(p_company uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO asset_document_types (
        company_id, code, name, applies_to, requires_expiry, requires_inspection,
        personal, cadence, sensitivity
    )
    SELECT p_company, 'official_letter', 'Official letter', 'company', false, false,
           false, 'reference', 'ordinary'
    WHERE NOT EXISTS (
        SELECT 1 FROM asset_document_types existing
        WHERE existing.company_id = p_company AND lower(existing.code) = 'official_letter'
    );
END;
$$;

SELECT seed_filing_document_types(id) FROM companies;

CREATE OR REPLACE FUNCTION seed_asset_defaults_for_company() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM seed_asset_defaults(NEW.id);
    PERFORM seed_company_document_types(NEW.id);
    PERFORM seed_filing_document_types(NEW.id);
    RETURN NEW;
END;
$$;
