-- Particulars printed on a Bahrain commercial registration, plus the VAT
-- account number a tax invoice must show. The issue date is the establishment
-- date. The expiry date is the renewal date. Saving either date does not
-- renew the registration with the Ministry of Industry and Commerce.
-- Existing rows stay valid until someone enters the certificate dates.

ALTER TABLE company_registrations
    ADD COLUMN name_ar text NOT NULL DEFAULT '',
    ADD COLUMN legal_form text NOT NULL DEFAULT '',
    ADD COLUMN issue_date date,
    ADD COLUMN expiry_date date,
    ADD COLUMN legal_representative text NOT NULL DEFAULT '',
    ADD COLUMN representative_nationality text NOT NULL DEFAULT '',
    ADD COLUMN company_nationality text NOT NULL DEFAULT '',
    ADD COLUMN capital_bhd numeric(20, 3),
    ADD COLUMN commercial_address text NOT NULL DEFAULT '',
    ADD COLUMN po_box text NOT NULL DEFAULT '',
    ADD COLUMN phone text NOT NULL DEFAULT '',
    ADD COLUMN email text NOT NULL DEFAULT '',
    ADD COLUMN vat_account_number text NOT NULL DEFAULT '',
    ADD COLUMN authorized_signatory text NOT NULL DEFAULT '';

ALTER TABLE company_registrations
    DROP CONSTRAINT company_registrations_status_check;

ALTER TABLE company_registrations
    ADD CONSTRAINT company_registrations_status_check CHECK (
        status IN (
            'active',
            'inactive',
            'expired',
            'suspended',
            'cancelled',
            'under_liquidation'
        )
    ),
    ADD CONSTRAINT company_registrations_bahrain_check CHECK (
        char_length(name_ar) <= 200
        AND legal_form IN (
            '',
            'wll',
            'spc',
            'bsc',
            'bsc_closed',
            'general_partnership',
            'limited_partnership',
            'individual',
            'foreign_branch',
            'sijili',
            'holding'
        )
        AND char_length(legal_representative) <= 160
        AND char_length(representative_nationality) <= 80
        AND char_length(company_nationality) <= 80
        AND (capital_bhd IS NULL OR capital_bhd >= 0)
        AND char_length(commercial_address) <= 400
        AND char_length(po_box) <= 20
        AND char_length(phone) <= 40
        AND char_length(email) <= 120
        AND (
            vat_account_number = ''
            OR vat_account_number ~ '^[0-9]{15}$'
        )
        AND char_length(authorized_signatory) <= 160
        AND (
            issue_date IS NULL
            OR expiry_date IS NULL
            OR expiry_date >= issue_date
        )
    );
