-- Replace GPS delivery with the selected governorate, area and building number.
-- Existing orders remain intact; new orders no longer require or store coordinates.
DO $migration$
DECLARE
  v_definition text;
  v_old_declaration text := $old$  v_delivery_latitude double precision := nullif(p_customer->>'delivery_latitude', '')::double precision;
  v_delivery_longitude double precision := nullif(p_customer->>'delivery_longitude', '')::double precision;$old$;
  v_old_validation text := $old$  if v_delivery_latitude is null or v_delivery_longitude is null
     or v_delivery_latitude < -90 or v_delivery_latitude > 90
     or v_delivery_longitude < -180 or v_delivery_longitude > 180 then
    raise exception 'invalid delivery location';
  end if;$old$;
  v_old_insert text := $old$  insert into public.orders (name, phone, phone2, governorate, area, building_number, delivery_latitude, delivery_longitude, subtotal, shipping, total)
  values (v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_delivery_latitude, v_delivery_longitude, v_sub, v_ship, v_sub + v_ship)$old$;
BEGIN
  SELECT pg_get_functiondef('public.place_order(jsonb,jsonb)'::regprocedure) INTO v_definition;
  IF v_definition IS NULL THEN
    RAISE EXCEPTION 'place_order function was not found';
  END IF;
  IF strpos(v_definition, v_old_declaration) = 0 OR strpos(v_definition, v_old_validation) = 0 OR strpos(v_definition, v_old_insert) = 0 THEN
    RAISE EXCEPTION 'place_order does not contain the GPS delivery contract; migration stopped safely';
  END IF;
  v_definition := replace(v_definition, v_old_declaration, '');
  v_definition := replace(v_definition, v_old_validation, '');
  v_definition := replace(v_definition, v_old_insert, $new$  insert into public.orders (name, phone, phone2, governorate, area, building_number, subtotal, shipping, total)
  values (v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_sub, v_ship, v_sub + v_ship)$new$);
  EXECUTE v_definition;
END
$migration$;

ALTER TABLE public.orders
  DROP COLUMN IF EXISTS delivery_latitude,
  DROP COLUMN IF EXISTS delivery_longitude;
