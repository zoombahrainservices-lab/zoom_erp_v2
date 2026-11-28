-- Auto-detect is a staging type. It does not post and it does not
-- replace Sales invoices or Purchases bills.

ALTER TABLE import_sessions DROP CONSTRAINT import_sessions_type_check;
ALTER TABLE import_sessions ADD CONSTRAINT import_sessions_type_check CHECK (
    import_type IN (
        'customers', 'suppliers', 'customer_invoices', 'supplier_bills',
        'expenses', 'customer_receipts', 'supplier_payments', 'party_openings',
        'assets', 'staff_records', 'company_documents', 'detected_documents'
    )
);

ALTER TABLE import_mapping_profiles DROP CONSTRAINT import_mapping_profiles_type_check;
ALTER TABLE import_mapping_profiles ADD CONSTRAINT import_mapping_profiles_type_check CHECK (
    import_type IN (
        'customers', 'suppliers', 'customer_invoices', 'supplier_bills',
        'expenses', 'customer_receipts', 'supplier_payments', 'party_openings',
        'assets', 'staff_records', 'company_documents', 'detected_documents'
    )
);
