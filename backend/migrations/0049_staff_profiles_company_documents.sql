-- Staff profiles and company documents.
-- A staff row is not a login. A document date is not a journal.
-- Expiry does not delete a file. NEX and BIC are not given company books.
-- Retention periods below are not interchangeable:
--   worker file: Law No. 36 of 2012, Article 68, at least two years after the contract ends
--   VAT books and wage records: Decision No. 12 of 2018, Article 103(a), five years,
--     extended to ten years by the NBR notice of 28 February 2024
--   real-estate VAT records: Article 103(c), fifteen years

ALTER TABLE staff_members
    ADD COLUMN nationality text NOT NULL DEFAULT '',
    ADD COLUMN date_of_birth date,
    ADD COLUMN residence_class text NOT NULL DEFAULT '',
    ADD COLUMN residence_basis text NOT NULL DEFAULT '',
    ADD COLUMN residential_address text NOT NULL DEFAULT '',
    ADD COLUMN emergency_name text NOT NULL DEFAULT '',
    ADD COLUMN emergency_phone text NOT NULL DEFAULT '',
    ADD COLUMN registration_id uuid,
    ADD COLUMN branch_id uuid;

ALTER TABLE staff_members ADD CONSTRAINT staff_members_profile_check CHECK (
    char_length(nationality) <= 80
    AND char_length(residential_address) <= 400
    AND char_length(emergency_name) <= 120
    AND char_length(emergency_phone) <= 40
    AND residence_class IN ('', 'bahraini', 'gcc', 'other')
    AND residence_basis IN ('', 'citizen', 'gcc_national', 'sponsored', 'investor', 'other')
);

CREATE TABLE company_registrations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    cr_number text NOT NULL,
    base_number text NOT NULL DEFAULT '',
    branch_code text NOT NULL DEFAULT '',
    legal_name text NOT NULL,
    activity text NOT NULL DEFAULT '',
    status text NOT NULL DEFAULT 'active',
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT company_registrations_number_check CHECK (
        cr_number = btrim(cr_number)
        AND char_length(cr_number) BETWEEN 1 AND 40
        AND cr_number !~ '[[:space:]]'
    ),
    CONSTRAINT company_registrations_parts_check CHECK (
        char_length(base_number) <= 40
        AND char_length(branch_code) <= 20
        AND base_number = btrim(base_number)
        AND branch_code = btrim(branch_code)
    ),
    CONSTRAINT company_registrations_name_check CHECK (
        legal_name = btrim(legal_name)
        AND char_length(legal_name) BETWEEN 1 AND 200
        AND char_length(activity) <= 200
    ),
    CONSTRAINT company_registrations_status_check CHECK (status IN ('active', 'inactive'))
);

CREATE UNIQUE INDEX company_registrations_number_key
    ON company_registrations (company_id, cr_number);

CREATE TABLE company_branches (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    registration_id uuid NOT NULL,
    branch_code text NOT NULL,
    name text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT company_branches_registration_fkey
        FOREIGN KEY (company_id, registration_id)
        REFERENCES company_registrations (company_id, id) ON DELETE CASCADE,
    CONSTRAINT company_branches_code_check CHECK (
        branch_code = btrim(branch_code)
        AND char_length(branch_code) BETWEEN 1 AND 20
        AND char_length(name) <= 200
    )
);

CREATE UNIQUE INDEX company_branches_code_key
    ON company_branches (company_id, registration_id, branch_code);

CREATE TABLE company_premises (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    branch_id uuid,
    name text NOT NULL,
    address text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (company_id, id),
    CONSTRAINT company_premises_branch_fkey
        FOREIGN KEY (company_id, branch_id)
        REFERENCES company_branches (company_id, id) ON DELETE SET NULL,
    CONSTRAINT company_premises_name_check CHECK (
        name = btrim(name)
        AND char_length(name) BETWEEN 1 AND 160
        AND char_length(address) <= 400
    )
);

ALTER TABLE staff_members
    ADD CONSTRAINT staff_members_registration_fkey
        FOREIGN KEY (company_id, registration_id)
        REFERENCES company_registrations (company_id, id) ON DELETE SET NULL,
    ADD CONSTRAINT staff_members_branch_fkey
        FOREIGN KEY (company_id, branch_id)
        REFERENCES company_branches (company_id, id) ON DELETE SET NULL;

ALTER TABLE asset_document_types
    ADD COLUMN cadence text NOT NULL DEFAULT 'expiry',
    ADD COLUMN sensitivity text NOT NULL DEFAULT 'ordinary';

ALTER TABLE asset_document_types ADD CONSTRAINT asset_document_types_cadence_check CHECK (
    cadence IN ('expiry', 'recurring', 'reference')
);

ALTER TABLE asset_document_types ADD CONSTRAINT asset_document_types_sensitivity_check CHECK (
    sensitivity IN ('ordinary', 'personal', 'salary')
);

ALTER TABLE asset_requirement_rules DROP CONSTRAINT asset_requirement_rules_applies_check;
ALTER TABLE asset_requirement_rules ADD CONSTRAINT asset_requirement_rules_applies_check CHECK (
    applies_to IN ('asset', 'vehicle', 'equipment', 'person', 'staff', 'company')
);

ALTER TABLE asset_requirement_rules
    ADD COLUMN nationality_class text NOT NULL DEFAULT '',
    ADD COLUMN residence_basis text NOT NULL DEFAULT '',
    ADD COLUMN role_match text NOT NULL DEFAULT '',
    ADD COLUMN when_status text NOT NULL DEFAULT '';

ALTER TABLE asset_requirement_rules ADD CONSTRAINT asset_requirement_rules_staff_check CHECK (
    nationality_class IN ('', 'bahraini', 'gcc', 'other')
    AND residence_basis IN ('', 'citizen', 'gcc_national', 'sponsored', 'investor', 'other')
    AND char_length(role_match) <= 80
    AND when_status IN ('', 'active', 'left', 'suspended')
);

ALTER TABLE asset_documents
    ADD COLUMN staff_id uuid,
    ADD COLUMN registration_id uuid,
    ADD COLUMN branch_id uuid,
    ADD COLUMN premises_id uuid,
    ADD COLUMN title text NOT NULL DEFAULT '',
    ADD COLUMN issuing_country text NOT NULL DEFAULT '',
    ADD COLUMN expiry_state text,
    ADD COLUMN review_on date,
    ADD COLUMN notice_deadline date,
    ADD COLUMN notes text NOT NULL DEFAULT '',
    ADD COLUMN reporting_period text NOT NULL DEFAULT '',
    ADD COLUMN linked_bill_id uuid,
    ADD COLUMN linked_payment_id uuid,
    ADD COLUMN salary_related boolean NOT NULL DEFAULT false,
    ADD COLUMN archived_at timestamptz,
    ADD COLUMN retention_until date,
    ADD COLUMN legal_hold boolean NOT NULL DEFAULT false,
    ADD COLUMN disposed_at timestamptz;

UPDATE asset_documents
SET no_expiry = CASE WHEN expiry_date IS NOT NULL THEN false ELSE no_expiry END,
    expiry_state = CASE
        WHEN expiry_date IS NOT NULL THEN 'dated'
        WHEN no_expiry THEN 'no_expiry'
        ELSE 'unknown'
    END
WHERE expiry_state IS NULL;

ALTER TABLE asset_documents ALTER COLUMN expiry_state SET DEFAULT 'unknown';
ALTER TABLE asset_documents ALTER COLUMN expiry_state SET NOT NULL;

ALTER TABLE asset_documents DROP CONSTRAINT asset_documents_subject_check;
ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_subject_check CHECK (
    (
        asset_id IS NOT NULL
        AND staff_id IS NULL
        AND subject_user_id IS NULL
        AND subject_contact_id IS NULL
        AND NOT company_scope
    )
    OR (
        staff_id IS NOT NULL
        AND asset_id IS NULL
        AND NOT company_scope
    )
    OR (
        asset_id IS NULL
        AND staff_id IS NULL
        AND (subject_user_id IS NOT NULL) <> (subject_contact_id IS NOT NULL)
        AND NOT company_scope
    )
    OR (
        company_scope
        AND asset_id IS NULL
        AND staff_id IS NULL
        AND subject_user_id IS NULL
        AND subject_contact_id IS NULL
    )
);

ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_staff_fkey
    FOREIGN KEY (company_id, staff_id) REFERENCES staff_members (company_id, id);
ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_registration_fkey
    FOREIGN KEY (company_id, registration_id) REFERENCES company_registrations (company_id, id);
ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_branch_fkey
    FOREIGN KEY (company_id, branch_id) REFERENCES company_branches (company_id, id);
ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_premises_fkey
    FOREIGN KEY (company_id, premises_id) REFERENCES company_premises (company_id, id);
ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_bill_fkey
    FOREIGN KEY (linked_bill_id) REFERENCES supplier_bills (id) ON DELETE SET NULL;
ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_payment_fkey
    FOREIGN KEY (linked_payment_id) REFERENCES supplier_payments (id) ON DELETE SET NULL;

ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_expiry_state_check CHECK (
    expiry_state IN ('dated', 'no_expiry', 'not_applicable', 'unknown')
    AND (
        (expiry_state = 'dated' AND expiry_date IS NOT NULL AND NOT no_expiry)
        OR (expiry_state = 'no_expiry' AND expiry_date IS NULL AND no_expiry)
        OR (expiry_state IN ('not_applicable', 'unknown') AND expiry_date IS NULL AND NOT no_expiry)
    )
);

ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_profile_text_check CHECK (
    char_length(title) <= 160
    AND char_length(issuing_country) <= 80
    AND char_length(notes) <= 2000
    AND (
        reporting_period = ''
        OR reporting_period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'
    )
);

ALTER TABLE asset_documents ADD CONSTRAINT asset_documents_hold_check CHECK (
    NOT legal_hold OR disposed_at IS NULL
);

CREATE INDEX asset_documents_staff_idx
    ON asset_documents (company_id, staff_id)
    WHERE staff_id IS NOT NULL;

ALTER TABLE asset_document_links DROP CONSTRAINT asset_document_links_kind_check;
ALTER TABLE asset_document_links ADD CONSTRAINT asset_document_links_kind_check CHECK (
    record_kind IN (
        'organization', 'staff_member', 'asset', 'job',
        'sales_invoice', 'supplier_bill', 'direct_expense',
        'customer_receipt', 'supplier_payment',
        'registration', 'branch', 'premises'
    )
);

ALTER TABLE company_obligations ALTER COLUMN reminder_offsets SET DEFAULT ARRAY[60, 30, 14, 7, 0, -1];

CREATE TABLE document_retention_policies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    code text NOT NULL,
    name text NOT NULL,
    years integer,
    count_from text NOT NULL,
    source_title text NOT NULL,
    source_url text NOT NULL,
    verified_on date,
    note text NOT NULL DEFAULT '',
    UNIQUE (company_id, code),
    CONSTRAINT document_retention_policies_text_check CHECK (
        code = btrim(code)
        AND char_length(code) BETWEEN 1 AND 40
        AND char_length(name) BETWEEN 1 AND 120
        AND count_from IN ('leaving_date', 'tax_period_end', 'document_date')
        AND (years IS NULL OR years BETWEEN 1 AND 40)
        AND char_length(source_title) BETWEEN 1 AND 200
        AND char_length(source_url) BETWEEN 1 AND 300
        AND char_length(note) <= 2000
    )
);

CREATE OR REPLACE FUNCTION seed_company_document_types(p_company uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO asset_document_types (
        company_id, code, name, applies_to, requires_expiry, requires_inspection,
        personal, cadence, sensitivity
    )
    SELECT p_company, seed.code, seed.name, seed.applies_to,
           seed.requires_expiry, false, seed.personal, seed.cadence, seed.sensitivity
    FROM (VALUES
        ('invoice_copy', 'Invoice', 'financial', false, false, 'reference', 'ordinary'),
        ('supplier_bill_copy', 'Bill', 'financial', false, false, 'reference', 'ordinary'),
        ('expense_support', 'Expense', 'financial', false, false, 'reference', 'ordinary'),
        ('agreement', 'Agreement', 'company', false, false, 'reference', 'ordinary'),
        ('company_other', 'Other company document', 'company', false, false, 'reference', 'ordinary'),
        ('cr_certificate', 'Commercial registration certificate', 'company', false, false, 'reference', 'ordinary'),
        ('cr_branch', 'CR branch details', 'company', false, false, 'reference', 'ordinary'),
        ('activity_licence', 'Commercial activity licence', 'company', true, false, 'expiry', 'ordinary'),
        ('memorandum', 'Memorandum and articles', 'company', false, false, 'reference', 'ordinary'),
        ('board_resolution', 'Board or partner resolution', 'company', false, false, 'reference', 'ordinary'),
        ('signatory_record', 'Authorized signatory', 'company', false, false, 'reference', 'ordinary'),
        ('power_of_attorney', 'Power of attorney', 'company', true, false, 'expiry', 'ordinary'),
        ('ubo_declaration', 'UBO declaration', 'company', false, false, 'reference', 'ordinary'),
        ('premises_lease', 'Premises lease', 'company', true, false, 'expiry', 'ordinary'),
        ('lease_registration', 'Lease registration', 'company', false, false, 'reference', 'ordinary'),
        ('municipality_approval', 'Municipality approval', 'company', true, false, 'expiry', 'ordinary'),
        ('civil_defence', 'Civil Defence certificate', 'company', true, false, 'expiry', 'ordinary'),
        ('vat_certificate', 'VAT registration certificate', 'company', false, false, 'reference', 'ordinary'),
        ('vat_return', 'VAT return and acknowledgement', 'company', false, false, 'recurring', 'ordinary'),
        ('financial_statement', 'Financial statement', 'company', false, false, 'recurring', 'ordinary'),
        ('lmra_establishment', 'LMRA establishment document', 'company', true, false, 'expiry', 'ordinary'),
        ('sio_establishment', 'SIO establishment evidence', 'company', false, false, 'recurring', 'ordinary'),
        ('wps_submission', 'WPS submission and payment', 'company', false, false, 'recurring', 'salary'),
        ('company_insurance', 'Company insurance', 'company', true, false, 'expiry', 'ordinary'),
        ('bank_confirmation', 'Bank account confirmation', 'company', false, false, 'reference', 'ordinary'),
        ('cpr', 'CPR / Bahrain ID', 'staff', true, true, 'expiry', 'personal'),
        ('passport', 'Passport', 'staff', true, true, 'expiry', 'personal'),
        ('residence_permit', 'Residence permit', 'staff', true, true, 'expiry', 'personal'),
        ('visa', 'Visa', 'staff', true, true, 'expiry', 'personal'),
        ('lmra_work_permit', 'LMRA work permit', 'staff', true, true, 'expiry', 'personal'),
        ('staff_contract', 'Employment contract', 'staff', false, true, 'reference', 'personal'),
        ('contract_amendment', 'Contract amendment', 'staff', false, true, 'reference', 'personal'),
        ('sio_registration', 'SIO registration', 'staff', false, true, 'recurring', 'personal'),
        ('wps_evidence', 'Wage payment evidence', 'staff', false, true, 'recurring', 'salary'),
        ('qualification', 'Qualification', 'staff', false, true, 'reference', 'personal'),
        ('professional_licence', 'Professional licence', 'staff', true, true, 'expiry', 'personal'),
        ('staff_insurance', 'Staff insurance', 'staff', true, true, 'expiry', 'personal'),
        ('eligibility_certificate', 'Eligibility certificate', 'staff', true, true, 'expiry', 'personal'),
        ('leave_document', 'Leave or service document', 'staff', false, true, 'reference', 'personal'),
        ('termination_document', 'Termination document', 'staff', false, true, 'reference', 'personal'),
        ('staff_other', 'Other staff document', 'staff', false, true, 'reference', 'personal')
    ) AS seed(code, name, applies_to, requires_expiry, personal, cadence, sensitivity)
    WHERE NOT EXISTS (
        SELECT 1 FROM asset_document_types existing
        WHERE existing.company_id = p_company AND lower(existing.code) = seed.code
    );

    UPDATE asset_document_types
    SET cadence = seed.cadence,
        sensitivity = seed.sensitivity,
        personal = seed.personal
    FROM (VALUES
        ('staff_contract', 'reference', 'personal', true),
        ('cpr', 'expiry', 'personal', true),
        ('passport', 'expiry', 'personal', true),
        ('residence_permit', 'expiry', 'personal', true),
        ('visa', 'expiry', 'personal', true),
        ('wps_submission', 'recurring', 'salary', false),
        ('wps_evidence', 'recurring', 'salary', true)
    ) AS seed(code, cadence, sensitivity, personal)
    WHERE asset_document_types.company_id = p_company
      AND lower(asset_document_types.code) = seed.code;
END;
$$;

SELECT seed_company_document_types(id) FROM companies;

INSERT INTO asset_requirement_rules (
    company_id, code, document_type_id, applies_to,
    nationality_class, residence_basis, role_match, when_status, source_note
)
SELECT companies.id, seed.code, types.id, 'staff',
       seed.nationality_class, seed.residence_basis, seed.role_match, seed.when_status, seed.note
FROM companies
JOIN (VALUES
    ('staff_cpr_bahraini', 'cpr', 'bahraini', '', '', '', 'CPR for a Bahraini employee. A passport is not required by this rule.'),
    ('staff_cpr_gcc', 'cpr', 'gcc', '', '', '', 'CPR for a GCC employee. Residence permit and work permit are not required by this rule.'),
    ('staff_cpr_other', 'cpr', 'other', '', '', '', 'CPR for an employee who is neither Bahraini nor GCC.'),
    ('staff_passport_gcc', 'passport', 'gcc', '', '', '', 'Passport for a GCC employee. Not applied to a Bahraini employee.'),
    ('staff_passport_other', 'passport', 'other', '', '', '', 'Passport for an employee who is neither Bahraini nor GCC.'),
    ('staff_rp_sponsored', 'residence_permit', 'other', 'sponsored', '', '', 'Residence permit for a sponsored employee. Not applied to a Bahraini or GCC employee.'),
    ('staff_visa_sponsored', 'visa', 'other', 'sponsored', '', '', 'Visa for a sponsored employee. Not applied when the residence basis is citizen or GCC national.'),
    ('staff_lmra_sponsored', 'lmra_work_permit', 'other', 'sponsored', '', '', 'LMRA work permit for a sponsored employee. This is not a company establishment file.'),
    ('staff_contract', 'staff_contract', '', '', '', '', 'Employment contract. An open-ended contract has no manufactured end date.'),
    ('staff_sio_bahraini', 'sio_registration', 'bahraini', '', '', '', 'SIO evidence for a Bahraini employee. The reporting period is not an expiry date.'),
    ('staff_sio_gcc', 'sio_registration', 'gcc', '', '', '', 'SIO evidence for a GCC employee.'),
    ('staff_sio_other', 'sio_registration', 'other', '', '', '', 'SIO evidence for an employee who is neither Bahraini nor GCC.'),
    ('staff_wps_bahraini', 'wps_evidence', 'bahraini', '', '', '', 'Wage evidence. Salary files stay on a separate permission.'),
    ('staff_wps_gcc', 'wps_evidence', 'gcc', '', '', '', 'Wage evidence for a GCC employee.'),
    ('staff_wps_other', 'wps_evidence', 'other', '', '', '', 'Wage evidence for an employee who is neither Bahraini nor GCC.'),
    ('staff_licence_role', 'professional_licence', '', '', 'licence', '', 'Only when the job title contains the configured role text.'),
    ('staff_termination_left', 'termination_document', '', '', '', 'left', 'Asked after the employee has left. Leaving does not delete the file.')
) AS seed(code, type_code, nationality_class, residence_basis, role_match, when_status, note) ON true
JOIN asset_document_types types
  ON types.company_id = companies.id AND lower(types.code) = seed.type_code
WHERE NOT EXISTS (
    SELECT 1 FROM asset_requirement_rules existing
    WHERE existing.company_id = companies.id AND lower(existing.code) = lower(seed.code)
);

INSERT INTO company_registrations (
    company_id, cr_number, base_number, branch_code, legal_name, activity
)
SELECT companies.id, seed.cr_number, seed.base_number, seed.branch_code, seed.legal_name, seed.activity
FROM companies
JOIN (VALUES
    ('68542-01', '68542', '01', 'ZOOM REAL ESTATE & ADVERTISING CO. WLL', 'Real Estate'),
    ('68542-02', '68542', '02', 'ZOOM CONSULTANCY W.L.L.', 'Business Consultancy and Professional Services'),
    ('68542-03', '68542', '03', 'ZOOM TECHNOLOGY W.L.L.', 'Registered company'),
    ('68542-04', '68542', '04', 'ZOOM MARSHAL ARTS W.L.L', 'Registered company'),
    ('68542-05', '68542', '05', 'ZOOM SOLUTIONS W.L.L.', 'Logistics and Warehousing')
) AS seed(cr_number, base_number, branch_code, legal_name, activity) ON true
WHERE companies.name ILIKE '%zoom%'
  AND NOT EXISTS (
      SELECT 1 FROM company_registrations existing
      WHERE existing.company_id = companies.id AND existing.cr_number = seed.cr_number
  );

INSERT INTO company_branches (company_id, registration_id, branch_code, name)
SELECT registrations.company_id, registrations.id, registrations.branch_code, registrations.legal_name
FROM company_registrations registrations
WHERE registrations.branch_code <> ''
  AND NOT EXISTS (
      SELECT 1 FROM company_branches existing
      WHERE existing.company_id = registrations.company_id
        AND existing.registration_id = registrations.id
        AND existing.branch_code = registrations.branch_code
  );

INSERT INTO company_premises (company_id, name, address)
SELECT companies.id,
       'Office 12, Building 656',
       'Office 12, Building 656, Road 3625, Adliya 336, Manama, Kingdom of Bahrain'
FROM companies
WHERE companies.name ILIKE '%zoom%'
  AND NOT EXISTS (
      SELECT 1 FROM company_premises existing
      WHERE existing.company_id = companies.id AND existing.name = 'Office 12, Building 656'
  );

INSERT INTO document_retention_policies (
    company_id, code, name, years, count_from, source_title, source_url, verified_on, note
)
SELECT companies.id, seed.code, seed.name, seed.years, seed.count_from,
       seed.source_title, seed.source_url, DATE '2026-11-15', seed.note
FROM companies
JOIN (VALUES
    (
        'employee_file',
        'Worker file',
        2,
        'leaving_date',
        'Law No. 36 of 2012, Article 68',
        'https://www.lmra.gov.bh/files/cms/downloads/english_attachment/labour_law.pdf',
        'Minimum of two years after the employment contract ends. This is not the VAT period. A passport expiry does not delete the file.'
    ),
    (
        'vat_accounting',
        'VAT and accounting records',
        10,
        'tax_period_end',
        'Decision No. 12 of 2018, Article 103(a), and NBR notice of 28 February 2024',
        'https://madar.tax/en/vat/regulation/article/103',
        'Article 103(a) states five years from the end of the tax period. The NBR notice of 28 February 2024 extended paragraphs (a) and (b) to ten years. This is not the worker-file period.'
    ),
    (
        'vat_real_estate',
        'Real-estate VAT records',
        15,
        'tax_period_end',
        'Decision No. 12 of 2018, Article 103(c)',
        'https://madar.tax/en/vat/regulation/article/103',
        'Fifteen years from the end of the related tax period. The ten-year extension described for paragraphs (a) and (b) does not replace this period.'
    ),
    (
        'wage_records',
        'Wage and WPS records',
        10,
        'tax_period_end',
        'NBR retained-record list, salaries and wages, with Article 103(a) as extended on 28 February 2024',
        'https://www.lexismiddleeast.com/eJournal/2024-04-08_46/en',
        'Wage records listed for VAT retention follow the accounting period, which is longer than the two-year worker file. Linking a wage file does not post a second payroll.'
    )
) AS seed(code, name, years, count_from, source_title, source_url, note) ON true
WHERE NOT EXISTS (
    SELECT 1 FROM document_retention_policies existing
    WHERE existing.company_id = companies.id AND existing.code = seed.code
);

INSERT INTO asset_guidance_notes (
    company_id, code, title, body, source_url, verified_on, fetch_note
)
SELECT companies.id,
       'renewal_windows',
       'Renewal windows',
       'A renewal window is entered on the requirement, with its source and date. Zoom does not treat one service page as the rule for every permit, and it does not submit a renewal to a government portal.',
       'https://www.lmra.gov.bh/',
       DATE '2026-11-15',
       'Checked 15 November 2026. No universal LMRA, NPRA, or SIO lead time was copied into the reminder offsets.'
FROM companies
WHERE NOT EXISTS (
    SELECT 1 FROM asset_guidance_notes existing
    WHERE existing.company_id = companies.id AND existing.code = 'renewal_windows'
);

REVOKE ALL ON TABLE
    company_registrations, company_branches, company_premises, document_retention_policies
FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON
    company_registrations, company_branches, company_premises, document_retention_policies
TO zoom_app;

REVOKE DELETE, TRUNCATE ON
    company_registrations, company_branches, company_premises, document_retention_policies
FROM zoom_app;
