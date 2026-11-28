-- Party IDs are ZGC-ORG-{NUMBER}. Other document references keep the year.

ALTER TABLE reference_allocations
    DROP CONSTRAINT reference_allocations_text_check;

ALTER TABLE reference_allocations
    ADD CONSTRAINT reference_allocations_text_check CHECK (
        reference_text !~ '^ZGC-ZGC-'
        AND (
            reference_text ~ '^ZGC-[A-Z0-9]{2,4}-[0-9]{4}-[0-9]{6,}$'
            OR reference_text ~ '^ZGC-[A-Z]{3}-[A-Z0-9]{2,4}-[0-9]{4}-[0-9]{6,}$'
            OR reference_text ~ '^ZGC-ORG-[0-9]{6,}$'
        )
    );
