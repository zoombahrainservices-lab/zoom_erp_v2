-- One client keeps one Zoom commercial registration.
-- Events is not given a registration here. A binding is inserted only for a
-- vertical code and a CR number that the licensed catalog already pairs.
-- Historical invoices are not rewritten. A shared name is not a merge.

ALTER TABLE organizations
    ADD COLUMN owning_registration_id uuid;

ALTER TABLE organizations
    ADD CONSTRAINT organizations_owning_cr_fkey
        FOREIGN KEY (company_id, owning_registration_id)
        REFERENCES company_registrations (company_id, id);

CREATE INDEX organizations_owning_cr_idx
    ON organizations (company_id, owning_registration_id);

CREATE TABLE vertical_cr_bindings (
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    vertical_id uuid NOT NULL,
    registration_id uuid NOT NULL,
    confirmed boolean NOT NULL DEFAULT true,
    source text NOT NULL,
    PRIMARY KEY (company_id, vertical_id),
    CONSTRAINT vertical_cr_bindings_vertical_fkey
        FOREIGN KEY (company_id, vertical_id)
        REFERENCES business_verticals (company_id, id) ON DELETE CASCADE,
    CONSTRAINT vertical_cr_bindings_registration_fkey
        FOREIGN KEY (company_id, registration_id)
        REFERENCES company_registrations (company_id, id) ON DELETE CASCADE,
    CONSTRAINT vertical_cr_bindings_source_check CHECK (
        source = btrim(source) AND char_length(source) BETWEEN 1 AND 80
    )
);

INSERT INTO vertical_cr_bindings (company_id, vertical_id, registration_id, source)
SELECT verticals.company_id, verticals.id, registrations.id, 'licensed_catalog'
FROM business_verticals AS verticals
JOIN company_registrations AS registrations
    ON registrations.company_id = verticals.company_id
JOIN (VALUES
    ('REA', '68542-01'),
    ('ADV', '68542-01'),
    ('BCN', '68542-02'),
    ('PRS', '68542-02'),
    ('TSL', '68542-03'),
    ('SFS', '68542-03'),
    ('ECM', '68542-03'),
    ('SPT', '68542-04'),
    ('LOG', '68542-05'),
    ('WHS', '68542-05')
) AS catalog(vertical_code, cr_number)
    ON upper(verticals.code) = catalog.vertical_code
   AND registrations.cr_number = catalog.cr_number
ON CONFLICT (company_id, vertical_id) DO NOTHING;

CREATE TABLE client_ownership_reviews (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid REFERENCES organizations (id) ON DELETE CASCADE,
    other_organization_id uuid REFERENCES organizations (id) ON DELETE CASCADE,
    kind text NOT NULL,
    detail text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT client_ownership_reviews_kind_check CHECK (
        kind IN ('ambiguous_identity', 'cr_conflict', 'events_unmapped')
    ),
    CONSTRAINT client_ownership_reviews_detail_check CHECK (
        char_length(detail) BETWEEN 1 AND 400
    )
);

CREATE UNIQUE INDEX client_ownership_reviews_pair_key
    ON client_ownership_reviews (
        company_id,
        kind,
        COALESCE(organization_id, '00000000-0000-0000-0000-000000000000'::uuid),
        COALESCE(other_organization_id, '00000000-0000-0000-0000-000000000000'::uuid)
    );

INSERT INTO client_ownership_reviews (
    company_id, organization_id, other_organization_id, kind, detail
)
SELECT a.company_id, a.id, b.id, 'ambiguous_identity',
       'These clients share a phone, email, or tax identifier. A shared name is not a reason to merge them. Their invoices were left as recorded.'
FROM organizations AS a
JOIN organizations AS b
    ON b.company_id = a.company_id AND a.id < b.id
WHERE (
        party_phone_key(a.phone) IS NOT NULL
        AND party_phone_key(a.phone) = party_phone_key(b.phone)
    ) OR (
        party_email_key(a.email) IS NOT NULL
        AND party_email_key(a.email) = party_email_key(b.email)
    ) OR (
        party_tax_key(a.tax_identifier) IS NOT NULL
        AND party_tax_key(a.tax_identifier) = party_tax_key(b.tax_identifier)
    );

WITH invoice_facts AS (
    SELECT invoices.company_id,
           invoices.organization_id,
           COUNT(DISTINCT bindings.registration_id)
               FILTER (WHERE bindings.registration_id IS NOT NULL) AS mapped_count,
           BOOL_OR(
               invoices.vertical_id IS NOT NULL
               AND bindings.vertical_id IS NULL
               AND (
                   upper(verticals.code) IN ('EVN', 'EVENTS')
                   OR lower(verticals.name) IN ('events', 'zoom events')
               )
           ) AS events_unmapped,
           BOOL_OR(
               invoices.vertical_id IS NOT NULL
               AND bindings.vertical_id IS NULL
               AND NOT (
                   upper(verticals.code) IN ('EVN', 'EVENTS')
                   OR lower(verticals.name) IN ('events', 'zoom events')
               )
           ) AS other_unmapped
    FROM sales_invoices AS invoices
    LEFT JOIN business_verticals AS verticals ON verticals.id = invoices.vertical_id
    LEFT JOIN vertical_cr_bindings AS bindings
        ON bindings.company_id = invoices.company_id
       AND bindings.vertical_id = invoices.vertical_id
       AND bindings.confirmed
    GROUP BY invoices.company_id, invoices.organization_id
)
INSERT INTO client_ownership_reviews (company_id, organization_id, kind, detail)
SELECT facts.company_id,
       facts.organization_id,
       CASE WHEN facts.events_unmapped THEN 'events_unmapped' ELSE 'cr_conflict' END,
       CASE
           WHEN facts.events_unmapped THEN
               'Events has no confirmed commercial registration, or it disagrees with the client''s invoices. The client was not moved and the invoices were left as recorded.'
           ELSE
               'The client''s invoices do not confirm one Zoom commercial registration. The client was not moved and the invoices were left as recorded.'
       END
FROM invoice_facts AS facts
WHERE facts.mapped_count > 1
   OR facts.events_unmapped
   OR (facts.other_unmapped AND facts.mapped_count > 0);

WITH single_cr AS (
    SELECT invoices.organization_id,
           (ARRAY_AGG(DISTINCT bindings.registration_id))[1] AS registration_id
    FROM sales_invoices AS invoices
    JOIN vertical_cr_bindings AS bindings
        ON bindings.company_id = invoices.company_id
       AND bindings.vertical_id = invoices.vertical_id
       AND bindings.confirmed
    GROUP BY invoices.organization_id
    HAVING COUNT(DISTINCT bindings.registration_id) = 1
       AND COUNT(*) FILTER (
           WHERE invoices.vertical_id IS NOT NULL
             AND NOT EXISTS (
                 SELECT 1
                 FROM vertical_cr_bindings AS bound
                 WHERE bound.company_id = invoices.company_id
                   AND bound.vertical_id = invoices.vertical_id
                   AND bound.confirmed
             )
       ) = 0
)
UPDATE organizations
SET owning_registration_id = single_cr.registration_id
FROM single_cr
WHERE organizations.id = single_cr.organization_id
  AND organizations.owning_registration_id IS NULL;

CREATE TABLE enquiries (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE RESTRICT,
    handling_registration_id uuid,
    vertical_id uuid,
    subject text NOT NULL,
    detail text NOT NULL DEFAULT '',
    state text NOT NULL DEFAULT 'open',
    invoice_id uuid REFERENCES sales_invoices (id) ON DELETE SET NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT enquiries_handling_fkey
        FOREIGN KEY (company_id, handling_registration_id)
        REFERENCES company_registrations (company_id, id),
    CONSTRAINT enquiries_vertical_fkey
        FOREIGN KEY (company_id, vertical_id)
        REFERENCES business_verticals (company_id, id),
    CONSTRAINT enquiries_subject_check CHECK (
        subject = btrim(subject) AND char_length(subject) BETWEEN 1 AND 160
    ),
    CONSTRAINT enquiries_detail_check CHECK (char_length(detail) <= 2000),
    CONSTRAINT enquiries_state_check CHECK (state IN ('open', 'converted'))
);

CREATE INDEX enquiries_client_idx ON enquiries (company_id, organization_id, created_at);
CREATE INDEX enquiries_handling_idx ON enquiries (company_id, handling_registration_id);

REVOKE ALL ON TABLE vertical_cr_bindings, client_ownership_reviews, enquiries FROM PUBLIC;
GRANT SELECT ON vertical_cr_bindings TO zoom_app;
GRANT SELECT, INSERT ON client_ownership_reviews TO zoom_app;
GRANT SELECT, INSERT, UPDATE ON enquiries TO zoom_app;
REVOKE DELETE, TRUNCATE ON vertical_cr_bindings, client_ownership_reviews, enquiries FROM zoom_app;
