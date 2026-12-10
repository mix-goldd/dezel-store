-- Retain old orders with NULL coordinates while requiring a verified map pin for new orders.
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS delivery_latitude double precision,
  ADD COLUMN IF NOT EXISTS delivery_longitude double precision;

-- Keep the existing order placement body, stock locking, pricing and item creation intact.
DO $migration$
DECLARE
  v_definition text;
  v_old_declaration text := $old$  v_building_number text := btrim(coalesce(p_customer->>'building_number', ''));$old$;
  v_new_declaration text := $new$  v_building_number text := btrim(coalesce(p_customer->>'building_number', ''));
  v_delivery_latitude double precision := nullif(p_customer->>'delivery_latitude', '')::double precision;
  v_delivery_longitude double precision := nullif(p_customer->>'delivery_longitude', '')::double precision;$new$;
  v_old_validation text := $old$  if length(v_building_number) > 80 then raise exception 'invalid building number'; end if;$old$;
  v_new_validation text := $new$  if length(v_building_number) < 1 or length(v_building_number) > 80 then raise exception 'invalid building number'; end if;
  if v_delivery_latitude is null or v_delivery_longitude is null
     or v_delivery_latitude < -90 or v_delivery_latitude > 90
     or v_delivery_longitude < -180 or v_delivery_longitude > 180 then
    raise exception 'invalid delivery location';
  end if;$new$;
  v_old_insert text := $old$  insert into public.orders (name, phone, phone2, governorate, area, building_number, subtotal, shipping, total)
  values (v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_sub, v_ship, v_sub + v_ship)$old$;
  v_new_insert text := $new$  insert into public.orders (name, phone, phone2, governorate, area, building_number, delivery_latitude, delivery_longitude, subtotal, shipping, total)
  values (v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_delivery_latitude, v_delivery_longitude, v_sub, v_ship, v_sub + v_ship)$new$;
BEGIN
  SELECT pg_get_functiondef('public.place_order(jsonb,jsonb)'::regprocedure)
    INTO v_definition;

  IF v_definition IS NULL
     OR strpos(v_definition, v_old_declaration) = 0
     OR strpos(v_definition, v_old_validation) = 0
     OR strpos(v_definition, v_old_insert) = 0 THEN
    RAISE EXCEPTION 'place_order definition does not match the expected baseline; migration stopped without replacing it';
  END IF;

  v_definition := replace(v_definition, v_old_declaration, v_new_declaration);
  v_definition := replace(v_definition, v_old_validation, v_new_validation);
  v_definition := replace(v_definition, v_old_insert, v_new_insert);
  EXECUTE v_definition;
END
$migration$;
