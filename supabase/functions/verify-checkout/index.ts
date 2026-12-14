import { corsHeaders, jsonResponse } from '../_shared/stripe.ts';

Deno.serve((request) => {
  if (request.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  return jsonResponse({ error: 'Checkout status is available through your Stripe receipt.' }, 410);
});