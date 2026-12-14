import { corsHeaders, getServiceClient, getStripeClient, isUuid, jsonResponse } from '../_shared/stripe.ts';
import {
  buildStripeCheckoutLineItems,
  checkoutReplayConflict,
  totalInCents,
  validateCheckoutItems,
  type CatalogProduct,
} from '../_shared/checkout.ts';

const allowedOrigins = new Set([
  'https://awujayz-brand.lovable.app',
  'https://id-preview--b0555d0f-2963-4b2a-9ce3-1b095e47db6a.lovable.app',
  'http://localhost:8080',
]);

const cleanText = (value: unknown, maxLength: number) =>
  typeof value === 'string' ? value.trim().slice(0, maxLength) : '';

Deno.serve(async (request) => {
  if (request.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (request.method !== 'POST') return jsonResponse({ error: 'Method not allowed' }, 405);

  const origin = request.headers.get('origin');
  if (!origin || !allowedOrigins.has(origin)) return jsonResponse({ error: 'This checkout origin is not allowed.' }, 403);

  try {
    const body = await request.json();
    if (!body || typeof body !== 'object' || Array.isArray(body)) return jsonResponse({ error: 'Checkout details are invalid.' }, 400);

    const customerName = cleanText(body.customerName, 200);
    const customerEmail = cleanText(body.customerEmail, 320).toLowerCase();
    const checkoutRequestId = body.checkoutRequestId;
    if (!customerName || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(customerEmail) || !isUuid(checkoutRequestId)) {
      return jsonResponse({ error: 'Please provide a valid name, email, and retry checkout.' }, 400);
    }

    const admin = getServiceClient();
    const rawItems = body.items;
    if (!Array.isArray(rawItems) || rawItems.length < 1 || rawItems.length > 50) {
      return jsonResponse({ error: 'Your bag is empty or too large.' }, 400);
    }
    const productIds = [...new Set(rawItems.map((item) => item && typeof item === 'object' ? item.productId : null).filter(isUuid))];
    if (!productIds.length || productIds.length !== new Set(rawItems.map((item) => item && typeof item === 'object' ? item.productId : null)).size) {
      return jsonResponse({ error: 'One or more cart items are invalid.' }, 400);
    }

    const { data: products, error: productError } = await admin
      .from('products')
      .select('id,name,description,category,price,in_stock')
      .in('id', productIds);
    if (productError) throw productError;

    const catalog = (products ?? []) as unknown as (CatalogProduct & { image_url: string | null })[];
    const lines = validateCheckoutItems(rawItems, catalog);
    const total = totalInCents(lines);

    const { data: existingOrder, error: findError } = await admin
      .from('orders')
      .select('id')
      .eq('checkout_request_id', checkoutRequestId)
      .maybeSingle();
    if (findError) throw findError;
    if (existingOrder) return jsonResponse(checkoutReplayConflict(), 409);

    const stripe = getStripeClient();
    const { data: order, error: createError } = await admin.from('orders').insert({
      id: crypto.randomUUID(),
      brand: 'magic-potion',
      checkout_request_id: checkoutRequestId,
      customer_name: customerName,
      customer_email: customerEmail,
      shipping_address: 'Shipping address pending secure checkout.',
      subtotal: total / 100,
      shipping: 0,
      total: total / 100,
      currency: 'usd',
      payment_status: 'unpaid',
      status: 'pending',
    }).select('id,total').single();
    if (createError?.code === '23505') return jsonResponse(checkoutReplayConflict(), 409);
    if (createError || !order) throw createError ?? new Error('Unable to save your order.');

    const { error: itemError } = await admin.from('order_items').insert(lines.map((line) => ({
      order_id: order.id,
      product_id: line.product.id,
      product_name: line.product.name,
      selected_size: line.selectedSize,
      quantity: line.quantity,
      unit_price: line.unitAmount / 100,
      line_total: line.unitAmount * line.quantity / 100,
    })));
    if (itemError) {
      await admin.from('orders').delete().eq('id', order.id);
      throw itemError;
    }

    const session = await stripe.checkout.sessions.create({
      mode: 'payment',
      line_items: buildStripeCheckoutLineItems(lines),
      customer_email: customerEmail,
      customer_creation: 'always',
      shipping_address_collection: { allowed_countries: ['US'] },
      phone_number_collection: { enabled: true },
      automatic_tax: { enabled: true },
      client_reference_id: order.id,
      metadata: { order_id: order.id, brand: 'magic-potion' },
      payment_intent_data: { metadata: { order_id: order.id, brand: 'magic-potion' } },
      billing_address_collection: 'auto',
      success_url: `${origin}/magic-potion/shop?payment=success`,
      cancel_url: `${origin}/magic-potion/shop?payment=cancelled&order_id=${encodeURIComponent(order.id)}`,
    }, { idempotencyKey: `magic-potion-checkout-${checkoutRequestId}` });

    if (!session.url) throw new Error('Stripe did not return a Checkout link.');
    const { error: sessionSaveError } = await admin.from('orders').update({
      stripe_checkout_session_id: session.id,
    }).eq('id', order.id);
    if (sessionSaveError) throw sessionSaveError;

    return jsonResponse({ orderId: order.id, total: Number(order.total), url: session.url }, 201);
  } catch (error) {
    console.error('create-order checkout error:', error instanceof Error ? error.message : 'unknown error');
    const message = error instanceof Error ? error.message : 'We could not start checkout. Please try again.';
    return jsonResponse({ error: message.slice(0, 400) }, 500);
  }
});