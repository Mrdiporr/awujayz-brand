# Architecture decisions

- Create Magic Potion Stripe Checkout sessions only in Lovable Cloud functions using server-verified inline catalog prices; public checkout never mutates catalog payment references or returns an existing checkout URL on replay.
- Treat Stripe-signed webhook events as the payment authority and process event IDs idempotently so retries cannot duplicate order transitions.
- Never expose customer order or payment details through public checkout-status endpoints; use Stripe receipts for customer confirmation to prevent cross-customer data disclosure.