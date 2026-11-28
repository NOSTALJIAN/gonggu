# MINIYENA Lotte tracking recovery (v121)

Status: implemented and smoke-tested on 2026-11-28 (KST).

## Why

The existing Google Apps Script still called `gq_lotte_bridge_v22` regularly, but no longer called `gq_lotte_save_tracking_v25`. The last successful tracking save had been 2026-11-11 KST. The storefront and admin were therefore showing old or missing carrier movement history. The root cause inside Google Apps Script remains unavailable for inspection.

## Replacement

Migration: `sql/38-lotte-tracking-self-heal-v121.sql` (already applied in Supabase).

* `miniyena-lotte-tracking-poll-v121` (`10 * * * *`): request active Lotte invoice tracking through Tracker Delivery legacy v1 over `pg_net`.
* `miniyena-lotte-tracking-collect-v121` (`*/2 * * * *`): validate the provider's actual `kr.lotte` response, convert events and store via the **existing** `gq_lotte_save_tracking_v25` RPC. This also preserves the existing verified-delivered completion trigger.
* The existing private `gq_lotte_bridge_v22` authorization is used entirely inside PostgreSQL. No secret is copied into the public repository or a public browser.
* Private request state is in `gq_private.lotte_poll_v121`; no new client-facing role permissions, and order prices/payments are untouched.

Only confirmed courier shipments already eligible for tracking are polled. The worker skips invoices already independently verified as `DELIVERED`, throttles repeat attempts to at most once per 60 minutes per invoice, and caps each polling pass at 15 invoices. Missing/invalid provider replies are never treated as delivered. Internal errors remain in the private polling table.

## Verification on 2026-11-28

* The authenticated carrier response for a live Lotte invoice returned HTTP 200 and 15 actual carrier movements.
* Invoked `gq_private.lotte_poll_v121()` and `gq_private.lotte_collect_v121()` on the live project.
* Both outstanding Lotte shipment lookups completed and were saved via the existing RPC (HTTP 200 each).
* Two verified delivered shipments were reconciled by the existing completion trigger.
* Saved rows increased from six to eight; 22 actual events were stored across those two new rows.
* The existing buyer/admin partial parcel RPCs already return `tracking_events`, so no client or authorization change was necessary.
* `pg_cron` has both jobs active; the collect job has independently reported `succeeded`. Polling is registered and its next hourly run will be automatic.

## Operations

Read-only health query:

```sql
select result, http_status, count(*) as shipments, max(requested_at) as last_attempt
from gq_private.lotte_poll_v121 group by 1,2 order by 1,2;

select jobname,schedule,active from cron.job where jobname like '%lotte%' order by jobname;

select max(checked_at) as last_saved, count(*) filter (where checked_at>now()-interval '24 hours') as last_day
from gq_private.lotte_tracking_v25;
```

Manual emergency check (authorized DB operator only):

```sql
select gq_private.lotte_poll_v121();
-- After pg_net returns (asynchronous):
select gq_private.lotte_collect_v121();
```

## Limitations and recommended durable upgrade

This backup collector uses the deprecated **unauthenticated** V1 endpoint of Tracker Delivery, verified to respond on 2026-11-28. The provider explicitly warns that it may impose stricter rate limits and recommends a webhook-based API rather than frequent polling. At low current volume, hourly polling is the minimal no-new-credentials recovery path. For a long-term supported solution, configure an authenticated Tracking API/Webhook integration and replace this collector only after confirming production delivery events. Never invent tracking movement events or expose the bridge secret.

Existing old Google Apps Script was **not** modified; if it resumes, both paths may temporarily write the same verified carrier status.
