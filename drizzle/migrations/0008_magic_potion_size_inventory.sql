ALTER TABLE public.products
  ADD COLUMN is_sample boolean NOT NULL DEFAULT false,
  ADD COLUMN is_ready_for_sale boolean NOT NULL DEFAULT false;

DROP POLICY IF EXISTS "Anyone can view in-stock products" ON public.products;
DROP POLICY IF EXISTS "Admins can manage products" ON public.products;

CREATE POLICY "Anyone can view visible Magic Potion listings"
ON public.products
FOR SELECT
TO anon
USING (in_stock IS TRUE AND (is_sample IS TRUE OR is_ready_for_sale IS TRUE));

CREATE POLICY "Admins can view all products"
ON public.products
FOR SELECT
TO authenticated
USING (
  (select private.has_role((select auth.uid()), 'admin'::app_role))
  OR (in_stock IS TRUE AND (is_sample IS TRUE OR is_ready_for_sale IS TRUE))
);

CREATE POLICY "Admins can create products"
ON public.products
FOR INSERT
TO authenticated
WITH CHECK ((select private.has_role((select auth.uid()), 'admin'::app_role)));

CREATE POLICY "Admins can update products"
ON public.products
FOR UPDATE
TO authenticated
USING ((select private.has_role((select auth.uid()), 'admin'::app_role)))
WITH CHECK ((select private.has_role((select auth.uid()), 'admin'::app_role)));

CREATE POLICY "Admins can delete products"
ON public.products
FOR DELETE
TO authenticated
USING ((select private.has_role((select auth.uid()), 'admin'::app_role)));

CREATE TABLE public.product_inventory (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  size text NOT NULL,
  quantity_on_hand integer NOT NULL DEFAULT 0,
  quantity_reserved integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT product_inventory_size_length CHECK (length(trim(size)) BETWEEN 1 AND 50),
  CONSTRAINT product_inventory_nonnegative CHECK (quantity_on_hand >= 0 AND quantity_reserved >= 0),
  CONSTRAINT product_inventory_reserved_within_stock CHECK (quantity_reserved <= quantity_on_hand),
  CONSTRAINT product_inventory_product_size_unique UNIQUE (product_id, size)
);

CREATE TABLE public.inventory_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  inventory_id uuid NOT NULL REFERENCES public.product_inventory(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  selected_size text NOT NULL,
  quantity integer NOT NULL,
  status text NOT NULL DEFAULT 'reserved',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT inventory_reservations_quantity_positive CHECK (quantity > 0),
  CONSTRAINT inventory_reservations_status_valid CHECK (status IN ('reserved', 'released', 'consumed')),
  CONSTRAINT inventory_reservations_order_inventory_unique UNIQUE (order_id, inventory_id)
);

CREATE INDEX inventory_reservations_order_status_idx ON public.inventory_reservations (order_id, status);
CREATE INDEX inventory_reservations_inventory_idx ON public.inventory_reservations (inventory_id);
CREATE INDEX inventory_reservations_product_idx ON public.inventory_reservations (product_id);

ALTER TABLE public.product_inventory ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_reservations ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Admins can manage product inventory"
ON public.product_inventory
FOR ALL
TO authenticated
USING ((select private.has_role((select auth.uid()), 'admin'::app_role)))
WITH CHECK ((select private.has_role((select auth.uid()), 'admin'::app_role)));

CREATE POLICY "Admins can view inventory reservations"
ON public.inventory_reservations
FOR SELECT
TO authenticated
USING ((select private.has_role((select auth.uid()), 'admin'::app_role)));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.product_inventory TO authenticated;
GRANT SELECT ON public.inventory_reservations TO authenticated;
GRANT ALL ON public.product_inventory, public.inventory_reservations TO service_role;

CREATE TRIGGER update_product_inventory_updated_at
BEFORE UPDATE ON public.product_inventory
FOR EACH ROW EXECUTE FUNCTION private.update_updated_at_column();

CREATE TRIGGER audit_product_inventory_changes
AFTER INSERT OR UPDATE OR DELETE ON public.product_inventory
FOR EACH ROW EXECUTE FUNCTION private.audit_row_change();

CREATE OR REPLACE FUNCTION public.get_product_size_availability(p_product_ids uuid[])
RETURNS TABLE (product_id uuid, size text, is_available boolean)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT pi.product_id, pi.size, (pi.quantity_on_hand > pi.quantity_reserved) AS is_available
  FROM public.product_inventory AS pi
  JOIN public.products AS p ON p.id = pi.product_id
  WHERE pi.product_id = ANY (coalesce(p_product_ids, ARRAY[]::uuid[]))
    AND p.in_stock IS TRUE
    AND (p.is_sample IS TRUE OR p.is_ready_for_sale IS TRUE)
$$;
REVOKE ALL ON FUNCTION public.get_product_size_availability(uuid[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_product_size_availability(uuid[]) TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.create_magic_potion_order(
  p_order_id uuid,
  p_checkout_request_id text,
  p_customer_name text,
  p_customer_email text,
  p_items jsonb
)
RETURNS TABLE (order_id uuid, total numeric, items jsonb)
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  input_line jsonb;
  stored_line jsonb;
  product_row public.products%ROWTYPE;
  inventory_row public.product_inventory%ROWTYPE;
  product_uuid uuid;
  line_size text;
  line_quantity integer;
  unit_amount bigint;
  subtotal_cents bigint := 0;
  order_lines jsonb := '[]'::jsonb;
BEGIN
  IF p_order_id IS NULL OR p_checkout_request_id IS NULL OR length(p_checkout_request_id) > 100
     OR p_customer_name IS NULL OR length(trim(p_customer_name)) NOT BETWEEN 1 AND 200
     OR p_customer_email IS NULL OR length(p_customer_email) > 320
     OR p_customer_email !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
    RAISE EXCEPTION 'Checkout details are invalid.';
  END IF;

  IF jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) NOT BETWEEN 1 AND 50 THEN
    RAISE EXCEPTION 'Your bag is empty or too large.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_items) AS item(value)
    WHERE jsonb_typeof(item.value) <> 'object'
       OR coalesce(item.value->>'productId', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR coalesce(item.value->>'selectedSize', '') <> trim(coalesce(item.value->>'selectedSize', ''))
       OR length(coalesce(item.value->>'selectedSize', '')) NOT BETWEEN 1 AND 50
       OR coalesce(item.value->>'quantity', '') !~ '^[0-9]+$'
       OR (item.value->>'quantity')::integer NOT BETWEEN 1 AND 20
  ) THEN
    RAISE EXCEPTION 'One or more cart items are invalid.';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_items) AS item(value)
    GROUP BY lower(item.value->>'productId'), item.value->>'selectedSize'
    HAVING count(*) > 1
  ) THEN
    RAISE EXCEPTION 'Duplicate cart items are not allowed.';
  END IF;

  IF EXISTS (SELECT 1 FROM public.orders WHERE checkout_request_id = p_checkout_request_id) THEN
    RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'Checkout request was already used.';
  END IF;

  FOR input_line IN
    SELECT item.value
    FROM jsonb_array_elements(p_items) AS item(value)
    ORDER BY lower(item.value->>'productId'), item.value->>'selectedSize'
  LOOP
    product_uuid := (input_line->>'productId')::uuid;
    line_size := input_line->>'selectedSize';
    line_quantity := (input_line->>'quantity')::integer;

    SELECT * INTO product_row
    FROM public.products AS p
    WHERE p.id = product_uuid
    FOR SHARE;

    IF NOT FOUND OR product_row.in_stock IS NOT TRUE OR product_row.is_sample IS TRUE
       OR product_row.is_ready_for_sale IS NOT TRUE OR product_row.price IS NULL
       OR round(product_row.price * 100) < 1 THEN
      RAISE EXCEPTION 'One or more products are not ready for purchase.';
    END IF;

    SELECT * INTO inventory_row
    FROM public.product_inventory AS pi
    WHERE pi.product_id = product_uuid AND pi.size = line_size
    FOR UPDATE;

    IF NOT FOUND OR inventory_row.quantity_on_hand - inventory_row.quantity_reserved < line_quantity THEN
      RAISE EXCEPTION 'The selected size is unavailable or has insufficient stock.';
    END IF;

    unit_amount := round(product_row.price * 100)::bigint;
    subtotal_cents := subtotal_cents + unit_amount * line_quantity;
    IF subtotal_cents > 99999999 THEN
      RAISE EXCEPTION 'Your order total is outside the supported payment range.';
    END IF;

    order_lines := order_lines || jsonb_build_array(jsonb_build_object(
      'product_id', product_row.id,
      'product_name', product_row.name,
      'description', product_row.description,
      'category', product_row.category,
      'selected_size', line_size,
      'quantity', line_quantity,
      'unit_amount', unit_amount
    ));
  END LOOP;

  IF subtotal_cents < 1 THEN
    RAISE EXCEPTION 'A product has an invalid price.';
  END IF;

  INSERT INTO public.orders (
    id, brand, checkout_request_id, customer_name, customer_email, shipping_address,
    subtotal, shipping, total, currency, payment_status, status
  ) VALUES (
    p_order_id, 'magic-potion', p_checkout_request_id, trim(p_customer_name), lower(trim(p_customer_email)),
    'Shipping address pending secure checkout.', subtotal_cents::numeric / 100, 0,
    subtotal_cents::numeric / 100, 'usd', 'unpaid', 'pending'
  );

  FOR stored_line IN SELECT value FROM jsonb_array_elements(order_lines) AS lines(value)
  LOOP
    SELECT * INTO inventory_row
    FROM public.product_inventory AS pi
    WHERE pi.product_id = (stored_line->>'product_id')::uuid
      AND pi.size = stored_line->>'selected_size'
    FOR UPDATE;

    UPDATE public.product_inventory
    SET quantity_reserved = quantity_reserved + (stored_line->>'quantity')::integer
    WHERE id = inventory_row.id;

    INSERT INTO public.inventory_reservations (
      order_id, inventory_id, product_id, selected_size, quantity, status
    ) VALUES (
      p_order_id, inventory_row.id, inventory_row.product_id, inventory_row.size,
      (stored_line->>'quantity')::integer, 'reserved'
    );

    INSERT INTO public.order_items (
      order_id, product_id, product_name, selected_size, quantity, unit_price, line_total
    ) VALUES (
      p_order_id, (stored_line->>'product_id')::uuid, stored_line->>'product_name',
      stored_line->>'selected_size', (stored_line->>'quantity')::integer,
      (stored_line->>'unit_amount')::numeric / 100,
      ((stored_line->>'unit_amount')::numeric * (stored_line->>'quantity')::numeric) / 100
    );
  END LOOP;

  RETURN QUERY SELECT p_order_id, subtotal_cents::numeric / 100, order_lines;
END;
$$;
REVOKE ALL ON FUNCTION public.create_magic_potion_order(uuid, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_magic_potion_order(uuid, text, text, text, jsonb) TO service_role;

CREATE OR REPLACE FUNCTION public.release_magic_potion_inventory(p_order_id uuid)
RETURNS integer
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  reservation_row public.inventory_reservations%ROWTYPE;
  released_count integer := 0;
  target_order public.orders%ROWTYPE;
BEGIN
  SELECT * INTO target_order
  FROM public.orders
  WHERE id = p_order_id AND brand = 'magic-potion'
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN 0;
  END IF;

  FOR reservation_row IN
    SELECT * FROM public.inventory_reservations
    WHERE order_id = p_order_id AND status = 'reserved'
    ORDER BY inventory_id
    FOR UPDATE
  LOOP
    UPDATE public.product_inventory
    SET quantity_reserved = quantity_reserved - reservation_row.quantity
    WHERE id = reservation_row.inventory_id
      AND quantity_reserved >= reservation_row.quantity;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Inventory reservation could not be released safely.';
    END IF;

    UPDATE public.inventory_reservations
    SET status = 'released'
    WHERE id = reservation_row.id;
    released_count := released_count + 1;
  END LOOP;

  RETURN released_count;
END;
$$;
REVOKE ALL ON FUNCTION public.release_magic_potion_inventory(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.release_magic_potion_inventory(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.process_stripe_checkout_event(
  p_event_id text,
  p_event_type text,
  p_order_id uuid,
  p_session_id text,
  p_payment_intent_id text,
  p_amount_subtotal bigint,
  p_amount_total bigint,
  p_currency text,
  p_tax_amount bigint,
  p_shipping_address text,
  p_customer_name text,
  p_customer_email text,
  p_customer_phone text
)
RETURNS text
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  target_order public.orders%ROWTYPE;
  inserted_event_id uuid;
  reservation_row public.inventory_reservations%ROWTYPE;
  reservation_count integer := 0;
BEGIN
  IF p_event_id IS NULL OR p_event_id !~ '^evt_[A-Za-z0-9]+$' THEN
    RAISE EXCEPTION 'Invalid Stripe event ID';
  END IF;
  IF p_event_type NOT IN (
    'checkout.session.completed',
    'checkout.session.async_payment_succeeded',
    'checkout.session.async_payment_failed',
    'checkout.session.expired'
  ) THEN
    RAISE EXCEPTION 'Unsupported Stripe event type';
  END IF;

  INSERT INTO public.stripe_webhook_events (event_id, event_type)
  VALUES (p_event_id, p_event_type)
  ON CONFLICT (event_id) DO NOTHING
  RETURNING id INTO inserted_event_id;

  IF inserted_event_id IS NULL THEN
    RETURN 'duplicate';
  END IF;

  SELECT * INTO target_order
  FROM public.orders
  WHERE id = p_order_id AND brand = 'magic-potion'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Stripe event references an unknown Magic Potion order';
  END IF;

  IF p_event_type IN ('checkout.session.completed', 'checkout.session.async_payment_succeeded') THEN
    IF p_amount_subtotal IS DISTINCT FROM round(target_order.total * 100)::bigint
       OR p_amount_total IS NULL
       OR p_amount_total < p_amount_subtotal
       OR lower(coalesce(p_currency, '')) <> lower(target_order.currency)
       OR target_order.stripe_checkout_session_id IS DISTINCT FROM p_session_id THEN
      RAISE EXCEPTION 'Stripe session does not match its stored order';
    END IF;

    IF target_order.payment_status <> 'paid' THEN
      FOR reservation_row IN
        SELECT * FROM public.inventory_reservations
        WHERE order_id = target_order.id AND status = 'reserved'
        ORDER BY inventory_id
        FOR UPDATE
      LOOP
        UPDATE public.product_inventory
        SET quantity_on_hand = quantity_on_hand - reservation_row.quantity,
            quantity_reserved = quantity_reserved - reservation_row.quantity
        WHERE id = reservation_row.inventory_id
          AND quantity_on_hand >= reservation_row.quantity
          AND quantity_reserved >= reservation_row.quantity;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'Reserved stock could not be finalized safely.';
        END IF;

        UPDATE public.inventory_reservations
        SET status = 'consumed'
        WHERE id = reservation_row.id;
        reservation_count := reservation_count + 1;
      END LOOP;

      IF reservation_count = 0 THEN
        RAISE EXCEPTION 'No reserved stock exists for this Magic Potion order.';
      END IF;

      UPDATE public.orders
      SET payment_status = 'paid',
          status = CASE WHEN status IN ('processing', 'shipped', 'completed') THEN status ELSE 'paid' END,
          stripe_payment_intent_id = p_payment_intent_id,
          payment_reference = p_payment_intent_id,
          stripe_event_id = p_event_id,
          tax_amount = greatest(coalesce(p_tax_amount, 0), 0)::numeric / 100,
          shipping_address = coalesce(nullif(left(trim(p_shipping_address), 1000), ''), shipping_address),
          customer_name = coalesce(nullif(left(trim(p_customer_name), 200), ''), customer_name),
          customer_email = coalesce(nullif(left(lower(trim(p_customer_email)), 320), ''), customer_email),
          customer_phone = coalesce(nullif(left(trim(p_customer_phone), 50), ''), customer_phone)
      WHERE id = target_order.id;
    END IF;
    RETURN 'processed';
  END IF;

  IF target_order.stripe_checkout_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'Stripe session does not match its stored order';
  END IF;

  IF p_event_type = 'checkout.session.async_payment_failed' THEN
    UPDATE public.orders
    SET payment_status = 'failed', stripe_event_id = p_event_id
    WHERE id = target_order.id AND payment_status = 'unpaid';
    PERFORM public.release_magic_potion_inventory(target_order.id);
  ELSIF p_event_type = 'checkout.session.expired' THEN
    UPDATE public.orders
    SET status = 'cancelled', stripe_event_id = p_event_id
    WHERE id = target_order.id AND payment_status = 'unpaid' AND status = 'pending';
    PERFORM public.release_magic_potion_inventory(target_order.id);
  END IF;

  RETURN 'processed';
END;
$$;
REVOKE ALL ON FUNCTION public.process_stripe_checkout_event(text, text, uuid, text, text, bigint, bigint, text, bigint, text, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_stripe_checkout_event(text, text, uuid, text, text, bigint, bigint, text, bigint, text, text, text, text) TO service_role;