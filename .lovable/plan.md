# Magic Potion Catalog and Stripe Purchase Plan

## Goal
Give customers real Magic Potion products with verified prices and available inventory, and let them complete card purchases through the existing Stripe checkout.

## Confirmed Current State
- The live `products` catalog has no rows, so there is nothing currently displayed for sale.
- Product management currently supports price and only an in-stock switch; it does not record unit counts.
- The shop reads saleable products from the catalog and sends checkout requests to the existing secure order function.
- Checkout totals are derived from catalog prices, and signed Stripe webhooks update order payment status.

## Scope and Build Order
1. Extend catalog inventory to track separate counts for each size. Block unavailable sizes, protect availability during open checkouts, and deduct inventory only after a signed Stripe event confirms payment.
2. Update the protected admin product screen to create and edit product details, prices, images, size options, and stock counts, with validation and clear low/out-of-stock indicators.
3. Update the storefront to show current product prices and size-level availability, prevent customers from adding unavailable sizes or quantities, and refresh/revalidate stock when checkout begins.
4. Make order creation reserve available units atomically so concurrent checkouts cannot sell the same stock. Release reservations when checkout fails or expires; finalize inventory only when a verified Stripe payment event is processed. Keep event retries idempotent and do not alter orders already paid or otherwise settled.
5. Add the owner's real product catalog and starting stock after the owner confirms the photographed items are current and supplies each item's price, sizes, descriptions, and starting quantities by size. The public Instagram profile shows a pink jacket marked “Team Baby Selena,” a black embroidered Magic Potion cap, and a cream-and-green embroidered Magic Potion cap, but the public posts provide no prices, size options, or inventory counts. Do not invent those values.
6. Verify product creation/editing, stock limits, out-of-stock behavior, failed/canceled checkout, successful payment updates, order visibility, and mobile/desktop shop journeys.

## Technical Notes
- Keep product pricing server-verified; Stripe Checkout line items must be generated from the current trusted catalog, never from browser-submitted totals.
- Use additive Lovable Cloud schema changes for stock counts and any checkout reservation state, with access limited to admins and trusted checkout/webhook functions.
- Ensure database-side inventory reservation and payment finalization are transactional and safe under concurrent requests.
- Preserve the existing Stripe-signed webhook as the authority for payment, and avoid returning customer order or payment details from public status endpoints.
- Keep product and order mutations in the established admin/order workflows and preserve audit visibility for admin catalog changes.

## Owner Inputs Needed
- Confirm whether the three photographed items are current products to sell; the public Instagram posts are dated February 2024.
- Accurate selling prices, descriptions/categories, size options, and initial counts for each size. Instagram images can provide reference photos, but not verified prices or stock.
- Per-size inventory tracking and payment-confirmed deductions are confirmed.