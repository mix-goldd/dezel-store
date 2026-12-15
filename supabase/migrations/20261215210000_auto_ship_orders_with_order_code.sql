-- New orders are immediately eligible for receipt confirmation.
-- The order code is never stored as raw text in the receipt link: only its SHA-256 digest is kept.
ALTER TABLE public.receipt_claim_links
  ADD COLUMN IF NOT EXISTS auto_code_hash text;

CREATE OR REPLACE FUNCTION public.receipt_claim_status(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_link public.receipt_claim_links%ROWTYPE;
  v_state text;
BEGIN
  SELECT * INTO v_link
  FROM public.receipt_claim_links
  WHERE order_id = p_order_id
  ORDER BY issued_at DESC, id DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'not_found');
  END IF;

  v_state := CASE
    WHEN v_link.consumed_at IS NOT NULL THEN 'consumed'
    WHEN v_link.revoked_at IS NOT NULL THEN 'revoked'
    WHEN v_link.code_mac IS NULL AND v_link.auto_code_hash IS NULL THEN 'awaiting_code'
    WHEN v_link.attempts >= v_link.max_attempts THEN 'locked'
    WHEN v_link.expires_at <= clock_timestamp() THEN 'expired'
    ELSE 'active'
  END;

  RETURN jsonb_build_object(
    'status', v_state,
    'expires_at', v_link.expires_at,
    'attempts', v_link.attempts,
    'max_attempts', v_link.max_attempts,
    'issued_at', v_link.issued_at,
    'code_set_at', v_link.code_set_at,
    'consumed_at', v_link.consumed_at
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.receipt_claim_redeem(
  p_token_hash text,
  p_code_mac text,
  p_code_hash text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_order_id uuid;
  v_order_status text;
  v_link public.receipt_claim_links%ROWTYPE;
  v_now timestamptz := clock_timestamp();
  v_code_matches boolean := false;
BEGIN
  IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$'
     OR p_code_mac IS NULL OR p_code_mac !~ '^[0-9a-f]{64}$'
     OR (p_code_hash IS NOT NULL AND p_code_hash !~ '^[0-9a-f]{64}$') THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;

  SELECT order_id INTO v_order_id
  FROM public.receipt_claim_links
  WHERE token_hash = p_token_hash;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;

  SELECT status INTO v_order_status
  FROM public.orders
  WHERE id = v_order_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'order_not_eligible');
  END IF;

  SELECT * INTO v_link
  FROM public.receipt_claim_links
  WHERE token_hash = p_token_hash
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;

  IF v_link.consumed_at IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'already_used');
  END IF;
  IF v_link.revoked_at IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;
  IF v_order_status IN ('cancelled', 'returned') THEN
    RETURN jsonb_build_object('status', 'order_not_eligible');
  END IF;
  IF v_order_status <> 'shipped'
     OR (v_link.code_mac IS NULL AND v_link.auto_code_hash IS NULL) THEN
    RETURN jsonb_build_object('status', 'not_ready');
  END IF;
  IF v_link.expires_at <= v_now THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF v_link.attempts >= v_link.max_attempts THEN
    RETURN jsonb_build_object('status', 'locked');
  END IF;

  v_code_matches := v_link.code_mac = p_code_mac
    OR (v_link.auto_code_hash IS NOT NULL AND v_link.auto_code_hash = p_code_hash);
  IF NOT v_code_matches THEN
    UPDATE public.receipt_claim_links
    SET attempts = attempts + 1
    WHERE id = v_link.id;
    IF v_link.attempts + 1 >= v_link.max_attempts THEN
      RETURN jsonb_build_object('status', 'locked');
    END IF;
    RETURN jsonb_build_object('status', 'invalid');
  END IF;

  UPDATE public.orders SET status = 'delivered' WHERE id = v_order_id;
  UPDATE public.receipt_claim_links SET consumed_at = v_now WHERE id = v_link.id;

  RETURN jsonb_build_object('status', 'success', 'consumed_at', v_now);
END;
$function$;

-- Replace only the order/link insertion fragments of the current place_order function.
DO $migration$
DECLARE
  v_definition text;
  v_old_order text := $old$  insert into public.orders (name, phone, phone2, governorate, area, building_number, subtotal, shipping, total)
  values (v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_sub, v_ship, v_sub + v_ship)$old$;
  v_new_order text := $new$  insert into public.orders (status, name, phone, phone2, governorate, area, building_number, subtotal, shipping, total)
  values ('shipped', v_name, v_phone, v_phone2, v_gov, v_area, v_building_number, v_sub, v_ship, v_sub + v_ship)$new$;
  v_old_link text := $old$  INSERT INTO public.receipt_claim_links (order_id, token_hash, code_mac, issued_by, expires_at)
  VALUES (
    v_order.id,
    encode(extensions.digest(v_receipt_token, 'sha256'), 'hex'),
    NULL,
    'storefront',
    clock_timestamp() + interval '30 days'
  )$old$;
  v_new_link text := $new$  INSERT INTO public.receipt_claim_links (order_id, token_hash, code_mac, auto_code_hash, code_set_by, code_set_at, issued_by, expires_at)
  VALUES (
    v_order.id,
    encode(extensions.digest(v_receipt_token, 'sha256'), 'hex'),
    NULL,
    encode(extensions.digest(v_order.code, 'sha256'), 'hex'),
    'storefront-auto',
    clock_timestamp(),
    'storefront',
    clock_timestamp() + interval '30 days'
  )$new$;
BEGIN
  SELECT pg_get_functiondef('public.place_order(jsonb,jsonb)'::regprocedure) INTO v_definition;
  IF v_definition IS NULL OR strpos(v_definition, v_old_order) = 0 OR strpos(v_definition, v_old_link) = 0 THEN
    RAISE EXCEPTION 'place_order definition does not match the expected current baseline; migration stopped safely';
  END IF;
  v_definition := replace(v_definition, v_old_order, v_new_order);
  v_definition := replace(v_definition, v_old_link, v_new_link);
  EXECUTE v_definition;
END
$migration$;

REVOKE ALL ON FUNCTION public.receipt_claim_redeem(text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.receipt_claim_redeem(text, text, text) TO service_role;
