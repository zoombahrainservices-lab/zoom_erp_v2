-- A shipment's route is the origin and destination. The tracking reference
-- belongs to one shipment. Repeating a shipment copies the customer and the
-- route into a new project and leaves the tracking reference empty.
-- Existing projects keep a null route. This does not change jobs.kind, so a
-- project that is not a logistics shipment can still hold more than one invoice.

ALTER TABLE jobs
    ADD COLUMN origin text,
    ADD COLUMN destination text,
    ADD COLUMN tracking_reference text;

ALTER TABLE jobs
    ADD CONSTRAINT jobs_origin_check CHECK (
        origin IS NULL OR (
            origin = btrim(origin) AND char_length(origin) BETWEEN 1 AND 120
        )
    ),
    ADD CONSTRAINT jobs_destination_check CHECK (
        destination IS NULL OR (
            destination = btrim(destination) AND char_length(destination) BETWEEN 1 AND 120
        )
    ),
    ADD CONSTRAINT jobs_tracking_reference_check CHECK (
        tracking_reference IS NULL OR (
            tracking_reference = btrim(tracking_reference)
            AND char_length(tracking_reference) BETWEEN 1 AND 120
        )
    );
