-- Structured billing and shipping lines for customers and suppliers.
-- billing_address stays the line copied onto a document when that document is
-- issued. Existing issued invoices and bills are not updated. Empty structured
-- columns mean the party still has only its recorded billing_address text.
-- A shipping address does not post a charge, a tax, or a ledger entry.

ALTER TABLE organizations
    ADD COLUMN billing_building text NOT NULL DEFAULT '',
    ADD COLUMN billing_street text NOT NULL DEFAULT '',
    ADD COLUMN billing_block text NOT NULL DEFAULT '',
    ADD COLUMN billing_city text NOT NULL DEFAULT '',
    ADD COLUMN billing_country text NOT NULL DEFAULT '',
    ADD COLUMN billing_postal_code text NOT NULL DEFAULT '',
    ADD COLUMN shipping_same_as_billing boolean NOT NULL DEFAULT false,
    ADD COLUMN shipping_building text NOT NULL DEFAULT '',
    ADD COLUMN shipping_street text NOT NULL DEFAULT '',
    ADD COLUMN shipping_block text NOT NULL DEFAULT '',
    ADD COLUMN shipping_city text NOT NULL DEFAULT '',
    ADD COLUMN shipping_country text NOT NULL DEFAULT '',
    ADD COLUMN shipping_postal_code text NOT NULL DEFAULT '';

ALTER TABLE organizations
    ADD CONSTRAINT organizations_billing_building_length CHECK (char_length(billing_building) <= 80),
    ADD CONSTRAINT organizations_billing_street_length CHECK (char_length(billing_street) <= 120),
    ADD CONSTRAINT organizations_billing_block_length CHECK (char_length(billing_block) <= 80),
    ADD CONSTRAINT organizations_billing_city_length CHECK (char_length(billing_city) <= 80),
    ADD CONSTRAINT organizations_billing_country_length CHECK (char_length(billing_country) <= 80),
    ADD CONSTRAINT organizations_billing_postal_length CHECK (char_length(billing_postal_code) <= 16),
    ADD CONSTRAINT organizations_shipping_building_length CHECK (char_length(shipping_building) <= 80),
    ADD CONSTRAINT organizations_shipping_street_length CHECK (char_length(shipping_street) <= 120),
    ADD CONSTRAINT organizations_shipping_block_length CHECK (char_length(shipping_block) <= 80),
    ADD CONSTRAINT organizations_shipping_city_length CHECK (char_length(shipping_city) <= 80),
    ADD CONSTRAINT organizations_shipping_country_length CHECK (char_length(shipping_country) <= 80),
    ADD CONSTRAINT organizations_shipping_postal_length CHECK (char_length(shipping_postal_code) <= 16);
