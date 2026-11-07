-- Numeric division rounds to at least 16 significant digits but no more scale than the
-- operands need, so `x / 100` lost digits once a discount or tax reached about
-- 100,000,000 BHD and the result was then rounded twice. Multiplication is exact.
-- Stored document amounts are never recalculated by this function.
CREATE OR REPLACE FUNCTION sales_line_amounts(
    p_quantity numeric,
    p_unit_price numeric,
    p_discount_kind text,
    p_discount_value numeric,
    p_tax_rate numeric
) RETURNS TABLE (
    extended_amount numeric,
    discount_amount numeric,
    net_amount numeric,
    tax_amount numeric,
    line_total numeric
)
LANGUAGE sql
IMMUTABLE
AS $$
    WITH priced AS (
        SELECT round(p_quantity * p_unit_price, 3) AS extended_amount
    ),
    discounted AS (
        SELECT
            extended_amount,
            CASE p_discount_kind
                WHEN 'percent' THEN round(extended_amount * p_discount_value * 0.01, 3)
                WHEN 'amount' THEN p_discount_value
            END AS discount_amount
        FROM priced
    )
    SELECT
        extended_amount,
        discount_amount,
        extended_amount - discount_amount,
        round((extended_amount - discount_amount) * p_tax_rate * 0.01, 3),
        (extended_amount - discount_amount)
            + round((extended_amount - discount_amount) * p_tax_rate * 0.01, 3)
    FROM discounted;
$$;
