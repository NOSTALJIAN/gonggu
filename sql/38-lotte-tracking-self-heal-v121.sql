
-- MINIYENA v121: restore hourly Lotte carrier evidence using database cron.
-- Direct, read-only carrier lookup: legacy Tracker Delivery V1, checked 2026-11-28.
-- All order writes still flow through the existing authenticated save RPC/trigger.
-- Neither bridge secrets nor shipment records become public API data.
CREATE TABLE IF NOT EXISTS gq_private.lotte_poll_v121 (
  tracking_number text PRIMARY KEY CHECK (tracking_number ~ '^[0-9]{4,30}$'),
  request_id bigint,
  requested_at timestamptz,
  processed_at timestamptz,
  result text,
  http_status integer,
  error_detail text
);
REVOKE ALL ON gq_private.lotte_poll_v121 FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION gq_private.lotte_poll_v121()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $body$
DECLARE
  v_secret text;
  v_tracking text;
  v_request_id bigint;
  v_enqueued integer := 0;
BEGIN
  IF NOT pg_catalog.pg_try_advisory_xact_lock(20261128, 1211) THEN
    RETURN 0;
  END IF;
  SELECT bridge_secret INTO v_secret
    FROM gq_private.lotte_bridge_auth_v22 WHERE singleton_id=1;
  IF v_secret IS NULL THEN
    RAISE EXCEPTION 'Lotte bridge authentication not configured';
  END IF;

  FOR v_tracking IN
    SELECT candidates.invoice
    FROM (
      SELECT DISTINCT
        pg_catalog.regexp_replace(btrim(value->>'tracking_number'), '[[:space:]-]', '', 'g') AS invoice
      FROM pg_catalog.jsonb_array_elements(
        public.gq_lotte_bridge_v22(v_secret, 'list')->'shipments'
      ) AS value
    ) candidates
    LEFT JOIN gq_private.lotte_poll_v121 prior ON prior.tracking_number=candidates.invoice
    WHERE candidates.invoice ~ '^[0-9]{4,30}$'
      AND (prior.requested_at IS NULL OR prior.requested_at < pg_catalog.clock_timestamp() - interval '60 minutes')
      AND NOT EXISTS (
        SELECT 1 FROM gq_private.lotte_tracking_v25 old
        WHERE pg_catalog.regexp_replace(old.tracking_number, '[[:space:]-]', '', 'g')=candidates.invoice
          AND old.status_code='DELIVERED'
      )
    ORDER BY prior.requested_at NULLS FIRST, candidates.invoice
    LIMIT 15
  LOOP
    BEGIN
      SELECT net.http_get(
        url => 'https://apis.tracker.delivery/carriers/kr.lotte/tracks/' || v_tracking,
        headers => '{"Accept":"application/json"}'::jsonb,
        timeout_milliseconds => 12000
      ) INTO v_request_id;

      INSERT INTO gq_private.lotte_poll_v121
        (tracking_number, request_id, requested_at, processed_at, result, http_status, error_detail)
      VALUES (v_tracking, v_request_id, pg_catalog.clock_timestamp(), NULL, 'pending', NULL, NULL)
      ON CONFLICT (tracking_number) DO UPDATE
        SET request_id=excluded.request_id,
            requested_at=excluded.requested_at,
            processed_at=NULL, result='pending', http_status=NULL, error_detail=NULL;
      v_enqueued := v_enqueued+1;
    EXCEPTION WHEN OTHERS THEN
      -- One tracking lookup failing must not interrupt the other shipments.
      INSERT INTO gq_private.lotte_poll_v121
        (tracking_number, request_id, requested_at, processed_at, result, error_detail)
      VALUES (v_tracking, NULL, pg_catalog.clock_timestamp(), pg_catalog.clock_timestamp(), 'request_error', left(SQLERRM,180))
      ON CONFLICT (tracking_number) DO UPDATE
        SET request_id=NULL, requested_at=excluded.requested_at,
            processed_at=excluded.processed_at, result='request_error',
            error_detail=excluded.error_detail;
    END;
  END LOOP;
  RETURN v_enqueued;
END;
$body$;

CREATE OR REPLACE FUNCTION gq_private.lotte_collect_v121()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $body$
DECLARE
  rec record;
  v_secret text;
  v_payload jsonb;
  v_events jsonb;
  v_state text;
  v_code text;
  v_event_time text;
  v_label text;
  v_saved boolean;
  v_processed integer := 0;
  v_result text;
  v_error text;
BEGIN
  IF NOT pg_catalog.pg_try_advisory_xact_lock(20261128, 1212) THEN
    RETURN 0;
  END IF;
  SELECT bridge_secret INTO v_secret
    FROM gq_private.lotte_bridge_auth_v22 WHERE singleton_id=1;
  IF v_secret IS NULL THEN
    RAISE EXCEPTION 'Lotte bridge authentication not configured';
  END IF;

  FOR rec IN
    SELECT p.tracking_number,p.request_id,p.requested_at,r.status_code,
           r.error_msg,r.content,r.id AS response_id
      FROM gq_private.lotte_poll_v121 p
      LEFT JOIN net._http_response r ON r.id=p.request_id
      WHERE p.processed_at IS NULL
        AND p.request_id IS NOT NULL
      ORDER BY p.requested_at
      LIMIT 50
  LOOP
    IF rec.response_id IS NULL AND rec.requested_at > pg_catalog.clock_timestamp() - interval '15 minutes' THEN
      CONTINUE;
    END IF;
    v_result := 'error';
    v_error := NULL;
    BEGIN
      IF rec.response_id IS NULL THEN
        v_result:='timeout';
        v_error:='No carrier response within 15 minutes';
      ELSIF rec.status_code<>200 OR rec.status_code IS NULL THEN
        v_result:='carrier_http_error';
        v_error:='Carrier HTTP '||coalesce(rec.status_code::text,'unknown');
      ELSE
        v_payload:=rec.content::jsonb;
        IF pg_catalog.jsonb_typeof(v_payload)<>'object'
            OR v_payload->'carrier'->>'id' IS DISTINCT FROM 'kr.lotte'
            OR pg_catalog.jsonb_typeof(v_payload->'progresses') IS DISTINCT FROM 'array' THEN
          v_result:='invalid_carrier_response';
          v_error:='Tracking provider did not return a validated Lotte event list';
        ELSE
          SELECT coalesce(pg_catalog.jsonb_agg(
              pg_catalog.jsonb_build_object(
                'time',left(coalesce(e->>'time',''),64),
                'status',left(coalesce(e->'status'->>'text','배송 처리'),160),
                'place',left(coalesce(e->'location'->>'name',''),200),
                'detail',left(coalesce(e->>'description',''),500)
              ) ORDER BY ord
            ),'[]'::jsonb)
            INTO v_events
          FROM (
            SELECT ev AS e, ord
              FROM pg_catalog.jsonb_array_elements(v_payload->'progresses') WITH ORDINALITY a(ev,ord)
              ORDER BY ord DESC LIMIT 20
          ) latest;
          v_state:=lower(coalesce(v_payload->'state'->>'id',''));
          v_code:=CASE v_state
            WHEN 'delivered' THEN 'DELIVERED'
            WHEN 'out_for_delivery' THEN 'OUT_FOR_DELIVERY'
            WHEN 'in_transit' THEN 'IN_TRANSIT'
            WHEN 'at_pickup' THEN 'AT_PICKUP'
            WHEN 'picked_up' THEN 'AT_PICKUP'
            WHEN 'information_received' THEN 'INFORMATION_RECEIVED'
            WHEN 'available_for_pickup' THEN 'AVAILABLE_FOR_PICKUP'
            WHEN 'attempt_fail' THEN 'ATTEMPT_FAIL'
            WHEN 'exception' THEN 'EXCEPTION'
            ELSE 'UNKNOWN' END;
          v_label:=left(coalesce(v_payload->'state'->>'text','배송 상태 미확인'),160);
          IF pg_catalog.jsonb_array_length(v_events)=0 THEN
            v_result:='no_carrier_events';
            v_error:='No actual movement events returned';
          ELSE
            v_event_time:=v_events->(pg_catalog.jsonb_array_length(v_events)-1)->>'time';
            v_saved:=public.gq_lotte_save_tracking_v25(
              v_secret,rec.tracking_number,v_code,v_label,v_event_time,v_events,''
            );
            v_result:=CASE WHEN v_saved THEN 'saved' ELSE 'not_active' END;
            IF NOT v_saved THEN v_error:='Shipment is no longer active'; END IF;
          END IF;
        END IF;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_result:='processing_error';
      v_error:=left(SQLERRM,180);
    END;
    UPDATE gq_private.lotte_poll_v121 SET
      processed_at=pg_catalog.clock_timestamp(),
      result=v_result,
      http_status=rec.status_code,
      error_detail=v_error
      WHERE tracking_number=rec.tracking_number
        AND request_id=rec.request_id AND processed_at IS NULL;
    v_processed:=v_processed+1;
  END LOOP;
  RETURN v_processed;
END;
$body$;

REVOKE ALL ON FUNCTION gq_private.lotte_poll_v121() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION gq_private.lotte_collect_v121() FROM PUBLIC, anon, authenticated;

-- Running every hour is conservative on the deprecated unauthenticated v1 API.
SELECT cron.schedule(
  'miniyena-lotte-tracking-poll-v121','10 * * * *',
  'SELECT gq_private.lotte_poll_v121();'
);
SELECT cron.schedule(
  'miniyena-lotte-tracking-collect-v121','*/2 * * * *',
  'SELECT gq_private.lotte_collect_v121();'
);
