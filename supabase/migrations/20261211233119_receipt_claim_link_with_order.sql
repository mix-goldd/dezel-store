-- Create a single bearer link with the order. The shipping code is deliberately
-- unknown at this point; admins set its keyed MAC after the order is shipped.
ALTER TABLE public.receipt_claim_links
  ALTER COLUMN code_mac DROP NOT NULL,
  ADD COLUMN IF NOT EXISTS code_set_by text,
  ADD COLUMN IF NOT EXISTS code_set_at timestamptz;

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
    WHEN v_link.code_mac IS NULL THEN 'awaiting_code'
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

-- Resolve an opaque token to its order only inside the service-role Edge Function.
CREATE OR REPLACE FUNCTION public.receipt_claim_order_id(p_token_hash text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_order_id uuid;
BEGIN
  IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RETURN NULL;
  END IF;
  SELECT order_id INTO v_order_id
  FROM public.receipt_claim_links
  WHERE token_hash = p_token_hash;
  RETURN v_order_id;
END;
$function$;

-- Store only the MAC of the carrier code; never store the raw code.
CREATE OR REPLACE FUNCTION public.receipt_claim_set_code(
  p_order_id uuid,
  p_code_mac text,
  p_set_by text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_order_status text;
  v_link public.receipt_claim_links%ROWTYPE;
  v_now timestamptz := clock_timestamp();
  v_expires_at timestamptz := clock_timestamp() + interval '48 hours';
BEGIN
  IF p_code_mac IS NULL OR p_code_mac !~ '^[0-9a-f]{64}$'
     OR p_set_by IS NULL OR length(btrim(p_set_by)) = 0 THEN
    RETURN jsonb_build_object('status', 'invalid_input');
  END IF;

  SELECT status INTO v_order_status
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'order_not_found');
  END IF;
  IF v_order_status <> 'shipped' THEN
    RETURN jsonb_build_object('status', 'order_not_shipped');
  END IF;

  SELECT * INTO v_link
  FROM public.receipt_claim_links
  WHERE order_id = p_order_id
    AND consumed_at IS NULL
    AND revoked_at IS NULL
  ORDER BY issued_at DESC, id DESC
  LIMIT 1
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'link_not_found');
  END IF;

  UPDATE public.receipt_claim_links
  SET code_mac = p_code_mac,
      code_set_by = btrim(p_set_by),
      code_set_at = v_now,
      expires_at = v_expires_at,
      attempts = 0
  WHERE id = v_link.id;

  RETURN jsonb_build_object('status', 'activated', 'expires_at', v_expires_at);
END;
$function$;

-- Redemption remains one-time and atomic; early link visits do not consume attempts.
CREATE OR REPLACE FUNCTION public.receipt_claim_redeem(p_token_hash text, p_code_mac text)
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
BEGIN
  IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$'
     OR p_code_mac IS NULL OR p_code_mac !~ '^[0-9a-f]{64}$' THEN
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
  IF v_order_status <> 'shipped' OR v_link.code_mac IS NULL THEN
    RETURN jsonb_build_object('status', 'not_ready');
  END IF;
  IF v_link.expires_at <= v_now THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF v_link.attempts >= v_link.max_attempts THEN
    RETURN jsonb_build_object('status', 'locked');
  END IF;
  IF v_link.code_mac <> p_code_mac THEN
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

REVOKE ALL ON FUNCTION public.receipt_claim_order_id(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.receipt_claim_set_code(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.receipt_claim_order_id(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.receipt_claim_set_code(uuid, text, text) TO service_role;

-- Extend place_order transactionally: generate an opaque 256-bit token, store only
-- its SHA-256 hash, and return the bearer token once to the customer for the invoice.
DO $migration$
DECLARE
  v_definition text;
  v_old_declaration text := $old$  v_order public.orders;
  v_sub numeric := 0;$old$;
  v_new_declaration text := $new$  v_order public.orders;
  v_receipt_token text;
  v_sub numeric := 0;$new$;
  v_old_insert text := $old$  returning * into v_order;

  for it in select * from jsonb_array_elements(p_items) loop$old$;
  v_new_insert text := $new$  returning * into v_order;

  v_receipt_token := encode(extensions.gen_random_bytes(32), 'hex');
  INSERT INTO public.receipt_claim_links (order_id, token_hash, code_mac, issued_by, expires_at)
  VALUES (
    v_order.id,
    encode(extensions.digest(v_receipt_token, 'sha256'), 'hex'),
    NULL,
    'storefront',
    clock_timestamp() + interval '30 days'
  );

  for it in select * from jsonb_array_elements(p_items) loop$new$;
  v_old_return text := $old$  return jsonb_build_object('number', v_order.number, 'subtotal', v_sub, 'shipping', v_ship, 'total', v_order.total, 'items', v_items);$old$;
  v_new_return text := $new$  return jsonb_build_object('number', v_order.number, 'code', v_order.code, 'receipt_token', v_receipt_token, 'subtotal', v_sub, 'shipping', v_ship, 'total', v_order.total, 'items', v_items);$new$;
BEGIN
  SELECT pg_get_functiondef('public.place_order(jsonb,jsonb)'::regprocedure)
    INTO v_definition;

  IF v_definition IS NULL
     OR strpos(v_definition, v_old_declaration) = 0
     OR strpos(v_definition, v_old_insert) = 0
     OR strpos(v_definition, v_old_return) = 0 THEN
    RAISE EXCEPTION 'place_order definition does not match the expected baseline; migration stopped without replacing it';
  END IF;

  v_definition := replace(v_definition, v_old_declaration, v_new_declaration);
  v_definition := replace(v_definition, v_old_insert, v_new_insert);
  v_definition := replace(v_definition, v_old_return, v_new_return);
  EXECUTE v_definition;
END
$migration$;
