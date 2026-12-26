-- Store the selected street separately from the area/district.
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS street text;

DO $migration$
DECLARE
  v_definition text;
  v_old_declaration text := $old$  v_gov text := btrim(coalesce(p_customer->>'governorate', ''));
  v_area text := btrim(coalesce(p_customer->>'area', ''));
  v_building_number text := btrim(coalesce(p_customer->>'building_number', ''));$old$;
  v_new_declaration text := $new$  v_gov text := btrim(coalesce(p_customer->>'governorate', ''));
  v_area text := btrim(coalesce(p_customer->>'area', ''));
  v_street text := btrim(coalesce(p_customer->>'street', ''));
  v_building_number text := btrim(coalesce(p_customer->>'building_number', ''));$new$;
  v_old_validation text := $old$  if length(v_gov) < 2 or length(v_gov) > 40 or length(v_area) < 2 or length(v_area) > 120 then raise exception 'invalid address'; end if;$old$;
  v_new_validation text := $new$  if length(v_gov) < 2 or length(v_gov) > 40 or length(v_area) < 2 or length(v_area) > 120 or length(v_street) < 2 or length(v_street) > 160 then raise exception 'invalid address'; end if;$new$;
  v_old_insert text := $old$  insert into public.orders (status, receipt_code, name, phone, phone2, governorate, area, building_number, subtotal, shipping, total)
  values ('shipped', v_receipt_code, v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_sub, v_ship, v_sub + v_ship)$old$;
  v_new_insert text := $new$  insert into public.orders (status, receipt_code, name, phone, phone2, governorate, area, street, building_number, subtotal, shipping, total)
  values ('shipped', v_receipt_code, v_name, v_phone, v_phone2, v_gov, v_area, v_street, v_building_number, v_sub, v_ship, v_sub + v_ship)$new$;
BEGIN
  SELECT pg_get_functiondef('public.place_order(jsonb,jsonb)'::regprocedure) INTO v_definition;
  IF v_definition IS NULL OR strpos(v_definition, v_old_declaration) = 0 OR strpos(v_definition, v_old_validation) = 0 OR strpos(v_definition, v_old_insert) = 0 THEN
    RAISE EXCEPTION 'place_order definition does not match the expected street migration baseline; migration stopped safely';
  END IF;
  v_definition := replace(v_definition, v_old_declaration, v_new_declaration);
  v_definition := replace(v_definition, v_old_validation, v_new_validation);
  v_definition := replace(v_definition, v_old_insert, v_new_insert);
  EXECUTE v_definition;
END
$migration$;
