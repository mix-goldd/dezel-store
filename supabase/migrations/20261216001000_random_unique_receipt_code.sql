-- Give every new order a separate random receipt code.
-- The code uses only uppercase A-Z and digits, and the unique index prevents reuse.
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS receipt_code text;

CREATE UNIQUE INDEX IF NOT EXISTS orders_receipt_code_unique
  ON public.orders (receipt_code)
  WHERE receipt_code IS NOT NULL;

CREATE OR REPLACE FUNCTION public.generate_receipt_code()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_bytes bytea := extensions.gen_random_bytes(12);
  v_alphabet text := 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  v_code text := '';
  i integer;
BEGIN
  FOR i IN 0..11 LOOP
    v_code := v_code || substr(v_alphabet, (get_byte(v_bytes, i) % 36) + 1, 1);
  END LOOP;
  RETURN v_code;
END;
$function$;

REVOKE ALL ON FUNCTION public.generate_receipt_code() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.generate_receipt_code() TO service_role;

DO $migration$
DECLARE
  v_definition text;
  v_old_declaration text := $old$  v_order public.orders;
  v_receipt_token text;$old$;
  v_new_declaration text := $new$  v_order public.orders;
  v_receipt_token text;
  v_receipt_code text := public.generate_receipt_code();$new$;
  v_old_order text := $old$  insert into public.orders (status, name, phone, phone2, governorate, area, building_number, subtotal, shipping, total)
  values ('shipped', v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_sub, v_ship, v_sub + v_ship)$old$;
  v_new_order text := $new$  insert into public.orders (status, receipt_code, name, phone, phone2, governorate, area, building_number, subtotal, shipping, total)
  values ('shipped', v_receipt_code, v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_sub, v_ship, v_sub + v_ship)$new$;
  v_old_link text := $old$    encode(extensions.digest(v_order.code, 'sha256'), 'hex'),$old$;
  v_new_link text := $new$    encode(extensions.digest(v_order.receipt_code, 'sha256'), 'hex'),$new$;
  v_old_return text := $old$  return jsonb_build_object('number', v_order.number, 'code', v_order.code, 'receipt_token', v_receipt_token,$old$;
  v_new_return text := $new$  return jsonb_build_object('number', v_order.number, 'code', v_order.code, 'receipt_code', v_order.receipt_code, 'receipt_token', v_receipt_token,$new$;
BEGIN
  SELECT pg_get_functiondef('public.place_order(jsonb,jsonb)'::regprocedure) INTO v_definition;
  IF v_definition IS NULL
     OR strpos(v_definition, v_old_declaration) = 0
     OR strpos(v_definition, v_old_order) = 0
     OR strpos(v_definition, v_old_link) = 0
     OR strpos(v_definition, v_old_return) = 0 THEN
    RAISE EXCEPTION 'place_order definition does not match the expected auto-shipping baseline; migration stopped safely';
  END IF;
  v_definition := replace(v_definition, v_old_declaration, v_new_declaration);
  v_definition := replace(v_definition, v_old_order, v_new_order);
  v_definition := replace(v_definition, v_old_link, v_new_link);
  v_definition := replace(v_definition, v_old_return, v_new_return);
  EXECUTE v_definition;
END
$migration$;
