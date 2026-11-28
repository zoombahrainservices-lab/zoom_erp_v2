-- The app role cannot create temporary tables. The foreign-line override
-- travels in a transaction-local setting instead. A dinar document never
-- sets that setting, so its formula is unchanged.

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
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    v_extended numeric;
    v_discount numeric;
    v_net numeric;
    v_tax numeric;
    v_total numeric;
    v_currency text;
    v_payload text;
    v_row jsonb;
    v_ordinal bigint;
BEGIN
    v_extended := round(p_quantity * p_unit_price, 3);
    IF p_discount_kind = 'percent' THEN
        v_discount := round(v_extended * p_discount_value * 0.01, 3);
    ELSIF p_discount_kind = 'amount' THEN
        v_discount := p_discount_value;
    ELSE
        v_discount := NULL;
    END IF;
    v_net := v_extended - v_discount;
    v_tax := round(v_net * p_tax_rate * 0.01, 3);
    v_total := v_net + v_tax;

    v_currency := current_setting('zoom.currency_code', true);
    v_payload := current_setting('zoom.fx_lines', true);
    IF v_currency IS NOT NULL
       AND v_currency <> ''
       AND v_currency <> 'BHD'
       AND v_payload IS NOT NULL
       AND v_payload <> ''
    THEN
        SELECT elem, ordinality
          INTO v_row, v_ordinal
          FROM jsonb_array_elements(v_payload::jsonb) WITH ORDINALITY AS listed(elem, ordinality)
         WHERE COALESCE(listed.elem->>'consumed', 'false') <> 'true'
           AND (listed.elem->>'quantity')::numeric = p_quantity
           AND (listed.elem->>'unit_price')::numeric = p_unit_price
           AND listed.elem->>'discount_kind' = p_discount_kind
           AND (listed.elem->>'discount_value')::numeric = p_discount_value
           AND (listed.elem->>'tax_rate')::numeric = p_tax_rate
         ORDER BY listed.ordinality
         LIMIT 1;
        IF FOUND THEN
            v_extended := (v_row->>'extended')::numeric;
            v_discount := (v_row->>'discount')::numeric;
            v_net := (v_row->>'net')::numeric;
            v_tax := (v_row->>'tax')::numeric;
            v_total := (v_row->>'total')::numeric;
            SELECT jsonb_agg(
                       CASE
                           WHEN listed.ordinality = v_ordinal THEN jsonb_set(listed.elem, '{consumed}', 'true'::jsonb)
                           ELSE listed.elem
                       END
                       ORDER BY listed.ordinality
                   )::text
              INTO v_payload
              FROM jsonb_array_elements(v_payload::jsonb) WITH ORDINALITY AS listed(elem, ordinality);
            PERFORM set_config('zoom.fx_lines', v_payload, true);
        END IF;
    END IF;

    extended_amount := v_extended;
    discount_amount := v_discount;
    net_amount := v_net;
    tax_amount := v_tax;
    line_total := v_total;
    RETURN NEXT;
END;
$$;
