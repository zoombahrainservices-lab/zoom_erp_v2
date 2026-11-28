-- Corrects the ownership backfill from 0058. That statement joined only invoices
-- that already had a confirmed registration, so a client with Events invoices
-- and one licensed registration was still assigned. This migration does not
-- change sales_invoices.
--
-- owning_registration_origin records who chose the registration.
-- invoice_history is the corrected backfill. manual is a later decision made
-- by a person, a form, or an import. A manual value is never cleared here.
-- An assignment made before this column existed is treated as the backfill
-- only when it is the registration that backfill would have written. Any
-- other existing registration is kept and marked manual.

ALTER TABLE organizations
    ADD COLUMN owning_registration_origin text;

WITH invoice_rows AS (
    SELECT invoices.organization_id,
           invoices.company_id,
           invoices.vertical_id,
           bindings.registration_id
    FROM sales_invoices AS invoices
    LEFT JOIN vertical_cr_bindings AS bindings
        ON bindings.company_id = invoices.company_id
       AND bindings.vertical_id = invoices.vertical_id
       AND bindings.confirmed
),
eligible AS (
    SELECT organization_id,
           (ARRAY_AGG(DISTINCT registration_id) FILTER (WHERE registration_id IS NOT NULL))[1] AS registration_id
    FROM invoice_rows
    GROUP BY organization_id
    HAVING COUNT(DISTINCT registration_id) FILTER (WHERE registration_id IS NOT NULL) = 1
       AND COUNT(*) FILTER (
           WHERE vertical_id IS NOT NULL
             AND registration_id IS NULL
       ) = 0
),
backfill AS (
    SELECT invoices.organization_id,
           (ARRAY_AGG(DISTINCT bindings.registration_id))[1] AS registration_id
    FROM sales_invoices AS invoices
    JOIN vertical_cr_bindings AS bindings
        ON bindings.company_id = invoices.company_id
       AND bindings.vertical_id = invoices.vertical_id
       AND bindings.confirmed
    GROUP BY invoices.organization_id
    HAVING COUNT(DISTINCT bindings.registration_id) = 1
)
UPDATE organizations
SET owning_registration_id = NULL
FROM backfill
WHERE organizations.id = backfill.organization_id
  AND organizations.owning_registration_id = backfill.registration_id
  AND organizations.owning_registration_origin IS DISTINCT FROM 'manual'
  AND NOT EXISTS (
      SELECT 1 FROM eligible WHERE eligible.organization_id = organizations.id
  );

WITH invoice_rows AS (
    SELECT invoices.organization_id,
           invoices.vertical_id,
           bindings.registration_id
    FROM sales_invoices AS invoices
    LEFT JOIN vertical_cr_bindings AS bindings
        ON bindings.company_id = invoices.company_id
       AND bindings.vertical_id = invoices.vertical_id
       AND bindings.confirmed
),
eligible AS (
    SELECT organization_id,
           (ARRAY_AGG(DISTINCT registration_id) FILTER (WHERE registration_id IS NOT NULL))[1] AS registration_id
    FROM invoice_rows
    GROUP BY organization_id
    HAVING COUNT(DISTINCT registration_id) FILTER (WHERE registration_id IS NOT NULL) = 1
       AND COUNT(*) FILTER (
           WHERE vertical_id IS NOT NULL
             AND registration_id IS NULL
       ) = 0
)
UPDATE organizations
SET owning_registration_origin = 'invoice_history'
FROM eligible
WHERE organizations.id = eligible.organization_id
  AND organizations.owning_registration_id = eligible.registration_id
  AND organizations.owning_registration_origin IS NULL;

UPDATE organizations
SET owning_registration_origin = 'manual'
WHERE owning_registration_id IS NOT NULL
  AND owning_registration_origin IS NULL;

ALTER TABLE organizations
    ADD CONSTRAINT organizations_owning_origin_check CHECK (
        (owning_registration_id IS NULL AND owning_registration_origin IS NULL)
        OR owning_registration_origin IN ('invoice_history', 'manual')
    );
