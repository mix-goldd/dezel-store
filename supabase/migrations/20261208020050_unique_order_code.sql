-- Keep the sequential internal order number, and expose a stable uppercase alphanumeric code.
-- The generated value is one-to-one with the identity number and protected by a UNIQUE constraint.
ALTER TABLE public.orders
  ADD COLUMN code text GENERATED ALWAYS AS ('DZ' || lpad(number::text, 6, '0')) STORED;

ALTER TABLE public.orders
  ADD CONSTRAINT orders_code_key UNIQUE (code);
