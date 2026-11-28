SELECT vertical_code, document_type, next_number::text
FROM reference_series
WHERE document_type = 'EXP'
ORDER BY vertical_code;
