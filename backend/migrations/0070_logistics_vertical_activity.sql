-- Logistics is one of the official company codes. Existing books had the
-- other verticals and activities, but not this one, so a new project could
-- not choose it. A linked activity is a reporting reference only.

CREATE OR REPLACE FUNCTION seed_business_results(p_company uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO business_verticals (company_id, code, name)
    SELECT p_company, 'LOG', 'Zoom Logistics'
    WHERE NOT EXISTS (
        SELECT 1 FROM business_verticals existing
        WHERE existing.company_id = p_company AND lower(existing.code) = 'log'
    );

    INSERT INTO business_activities (company_id, code, name)
    SELECT p_company, seed.code, seed.name
    FROM (VALUES
        ('OFFICE_RENT', 'Office Rent', 10),
        ('WAREHOUSE_RENT', 'Warehouse Rent', 20),
        ('ADVERTISING', 'Advertising', 30),
        ('EVENTS', 'Events', 40),
        ('MARTIAL_ARTS', 'Martial Arts', 50),
        ('CONSULTANCY', 'Consultancy', 60),
        ('ZOOM_IT', 'Zoom IT', 70),
        ('LOGISTICS', 'Logistics', 75)
    ) AS seed(code, name, sort_order)
    WHERE NOT EXISTS (
        SELECT 1 FROM business_activities existing
        WHERE existing.company_id = p_company AND lower(existing.code) = lower(seed.code)
    );

    UPDATE business_activities AS activity
    SET linked_vertical_id = vertical.id,
        updated_at = now()
    FROM business_verticals AS vertical
    WHERE activity.company_id = p_company
      AND vertical.company_id = p_company
      AND activity.code = 'LOGISTICS'
      AND vertical.code = 'LOG'
      AND activity.linked_vertical_id IS NULL
      AND activity.archived_at IS NULL;

    INSERT INTO reporting_groups (company_id, kind, name, activity_id, sort_order)
    SELECT activity.company_id, 'activity', activity.name, activity.id, seed.sort_order
    FROM business_activities AS activity
    JOIN (VALUES
        ('OFFICE_RENT', 10),
        ('WAREHOUSE_RENT', 20),
        ('ADVERTISING', 30),
        ('EVENTS', 40),
        ('MARTIAL_ARTS', 50),
        ('CONSULTANCY', 60),
        ('ZOOM_IT', 70),
        ('LOGISTICS', 75)
    ) AS seed(code, sort_order) ON lower(seed.code) = lower(activity.code)
    WHERE activity.company_id = p_company
      AND NOT EXISTS (
          SELECT 1 FROM reporting_groups existing
          WHERE existing.company_id = activity.company_id
            AND existing.activity_id = activity.id
            AND existing.archived_at IS NULL
      );

    INSERT INTO reporting_groups (company_id, kind, name, sort_order)
    SELECT p_company, seed.kind, seed.name, seed.sort_order
    FROM (VALUES
        ('external_company', 'NEX', 80),
        ('external_company', 'BIC', 90),
        ('project', 'TCP', 100)
    ) AS seed(kind, name, sort_order)
    WHERE NOT EXISTS (
        SELECT 1 FROM reporting_groups existing
        WHERE existing.company_id = p_company
          AND existing.kind = seed.kind
          AND lower(existing.name) = lower(seed.name)
          AND existing.archived_at IS NULL
    );

    PERFORM link_business_result_matches(p_company);
END;
$$;

INSERT INTO business_verticals (company_id, code, name)
SELECT companies.id, 'LOG', 'Zoom Logistics'
FROM companies
WHERE NOT EXISTS (
    SELECT 1 FROM business_verticals existing
    WHERE existing.company_id = companies.id AND lower(existing.code) = 'log'
);

INSERT INTO business_activities (company_id, code, name, linked_vertical_id)
SELECT companies.id, 'LOGISTICS', 'Logistics', vertical.id
FROM companies
JOIN business_verticals AS vertical
    ON vertical.company_id = companies.id AND vertical.code = 'LOG'
WHERE NOT EXISTS (
    SELECT 1 FROM business_activities existing
    WHERE existing.company_id = companies.id AND lower(existing.code) = 'logistics'
);

INSERT INTO reporting_groups (company_id, kind, name, activity_id, sort_order)
SELECT activity.company_id, 'activity', activity.name, activity.id, 75
FROM business_activities AS activity
WHERE activity.code = 'LOGISTICS'
  AND NOT EXISTS (
      SELECT 1 FROM reporting_groups existing
      WHERE existing.company_id = activity.company_id
        AND existing.activity_id = activity.id
        AND existing.archived_at IS NULL
  );
