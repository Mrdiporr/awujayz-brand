# Magic Potion Catalog and Stripe Purchase Plan

## Goal
Give customers real Magic Potion products with verified prices and available inventory, and let them complete card purchases through the existing Stripe checkout.

## Confirmed Current State
- The live `products` catalog has 0 rows, so there is nothing currently displayed for sale.
- The admin product editor stores product details and price, but stock is only a single in-stock switch; it has no size-level inventory.
- The shop reads products from the catalog, but currently offers fixed sizes (`S`–`XXL` or `One Size`) based on category, without per-size availability checks.
- Checkout already validates prices from the trusted catalog, saves orders and order items, and creates Stripe Checkout sessions. Signed, idempotent Stripe webhook processing updates paid orders, but does not yet reserve or deduct inventory.
- The checkout drawer still says payment is arranged after order review, which conflicts with the existing Stripe payment redirect and should be corrected.
- The public Instagram profile shows a pink jacket marked “Team Baby Selena,” a black embroidered Magic Potion cap, and a cream-and-green embroidered Magic Potion cap. Its visible posts do not provide prices, size options, or inventory counts.

## Scope and Build Order
1. Add a size-level inventory record for each product and size, plus per-order reservation records. Track quantities by size, block unavailable sizes, protect availability during open checkouts, and deduct on-hand stock only after a signed Stripe event confirms payment.
2. Update the protected admin product screen to create and edit product details, prices, images, size options, and stock counts, with validation and clear low/out-of-stock indicators.
3. Update the storefront to show current product prices and size-level availability, prevent customers from adding unavailable sizes or quantities, and refresh/revalidate stock when checkout begins.
4. Make order creation reserve available units atomically so concurrent checkouts cannot sell the same stock. Release reservations if Checkout creation fails, payment fails, or the session expires; finalize inventory only inside the existing verified, idempotent Stripe payment-event transaction. Do not alter orders already paid or otherwise settled.
5. Add the owner's real product catalog and starting stock after the owner confirms the photographed items are current and supplies each item's price, sizes, descriptions, and starting quantities by size. The public Instagram profile shows a pink jacket marked “Team Baby Selena,” a black embroidered Magic Potion cap, and a cream-and-green embroidered Magic Potion cap, but the public posts provide no prices, size options, or inventory counts. Do not invent those values.
6. Verify product creation/editing, stock limits, out-of-stock behavior, failed/canceled checkout, successful payment updates, order visibility, and mobile/desktop shop journeys.

## Technical Notes
- Keep product pricing server-verified; Stripe Checkout line items must be generated from the current trusted catalog, never from browser-submitted totals.
- Add inventory and reservation structures additively; only admins can view exact counts or edit them, while the storefront receives only the size availability it needs. Trusted checkout and webhook functions alone can reserve, release, or finalize stock.
- Perform reservation, payment finalization, and release transactionally in Lovable Cloud. Keep per-order reservation state so webhook retries cannot double-decrement stock.
- Preserve the existing Stripe-signed webhook as the authority for payment, and avoid returning customer order or payment details from public status endpoints.
- Keep product and order mutations in the established admin/order workflows and preserve audit visibility for admin catalog changes.
- Update the checkout copy to state that buyers continue directly to Stripe for payment.

## Owner Inputs Needed
- Confirm whether the three photographed items are current products to sell; the public Instagram posts are dated February 2024.
- Accurate selling prices, descriptions/categories, size options, and initial counts for each size. Instagram images can provide reference photos, but not verified prices or stock.
- Per-size inventory tracking and payment-confirmed deductions are confirmed.