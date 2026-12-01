-- 36: Calendar-grid roster format (second roster format, alongside ARMS).
-- The grid roster is one cell per day: OFF / RES / SBY1-3 / @LGW (layover day) or a flight duty such as
--   "CA B737 UR722 / EBB-HRE-LUN-EBB / 1130-2145"   (report 11:30, release 21:45, local time)
-- It has no per-sector times, no UTC and no block time, so those stay empty; the duty window is stored
-- in duty_start / duty_end. A multi-sector duty is ONE roster_duties row; the legs are derived by the
-- roster_duty_legs view from route + flight number (three-sector duties use one flight number throughout;
-- "UR200/1" means UR200 then UR201). ARMS rosters keep working unchanged.
-- Requires migrations 20 and 34. Safe to re-run.

DO $$ BEGIN
  IF to_regprocedure('roster_publish(jsonb,jsonb,uuid)') IS NULL THEN RAISE EXCEPTION 'Migration 36 requires migration 20.'; END IF;
  IF to_regprocedure('officer_user_ok(uuid)') IS NULL THEN RAISE EXCEPTION 'Migration 36 requires migration 34.'; END IF;
END $$;

-- ---------- columns ----------
ALTER TABLE crew_rosters
  ADD COLUMN IF NOT EXISTS source_format  text NOT NULL DEFAULT 'arms_table',
  ADD COLUMN IF NOT EXISTS roster_version text;            -- stamp printed on the roster, e.g. 'ver 30/1111:19:08'
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'crew_rosters_source_format_check') THEN
    ALTER TABLE crew_rosters ADD CONSTRAINT crew_rosters_source_format_check
      CHECK (source_format IN ('arms_table','calendar_grid'));
  END IF;
END $$;

ALTER TABLE roster_duties
  ADD COLUMN IF NOT EXISTS aircraft_type   text,           -- B737, CRJ, A330
  ADD COLUMN IF NOT EXISTS route           text,           -- EBB-HRE-LUN-EBB
  ADD COLUMN IF NOT EXISTS duty_code       text,           -- OFF, RES, SBY1, SBY2, SBY3, LVR (layover outbound), @LGW
  ADD COLUMN IF NOT EXISTS duty_start      text,           -- report time HH:MM, local
  ADD COLUMN IF NOT EXISTS duty_end        text,           -- release time HH:MM, local
  ADD COLUMN IF NOT EXISTS end_day_offset  smallint NOT NULL DEFAULT 0,   -- 1 when release is next day (+1)
  ADD COLUMN IF NOT EXISTS layover_station text;           -- LGW for a London layover

COMMENT ON COLUMN roster_duties.duty_start IS 'Report time (local) from a calendar-grid roster. For a flight duty, std_local is derived: report + 2h (A330) or + 1h30 (CRJ/B737).';
COMMENT ON COLUMN roster_duties.duty_end   IS 'Release time (local) from a calendar-grid roster.';

-- ---------- legs, derived ----------
CREATE OR REPLACE VIEW roster_duty_legs WITH (security_invoker = true) AS
WITH base AS (
  SELECT d.id AS duty_id, d.roster_id, d.duty_date, d.flight_number, string_to_array(d.route, '-') AS stops
    FROM roster_duties d
   WHERE d.route IS NOT NULL AND d.route <> ''
), legs AS (
  SELECT b.duty_id, b.roster_id, b.duty_date, b.flight_number, b.stops, g.seq,
         b.stops[g.seq] AS leg_from, b.stops[g.seq + 1] AS leg_to
    FROM base b, LATERAL generate_series(1, GREATEST(cardinality(b.stops) - 1, 0)) AS g(seq)
)
SELECT l.duty_id, l.roster_id, l.duty_date, l.seq::int AS seq, l.leg_from, l.leg_to,
       CASE
         WHEN l.flight_number ~ '^[A-Z]{2}[0-9]{2,4}/[0-9]{1,2}$' THEN
           substring(l.flight_number from '^[A-Z]{2}') ||
           (substring(l.flight_number from '^[A-Z]{2}([0-9]+)')::int + (l.seq - 1))::text   -- UR200/1: UR200, UR201
         ELSE l.flight_number                                                                -- one number on every sector
       END AS flight_number
  FROM legs l;
GRANT SELECT ON roster_duty_legs TO authenticated;

-- ---------- roster_publish: accept the new fields ----------
CREATE OR REPLACE FUNCTION roster_publish(p_meta jsonb, p_duties jsonb, p_crew_user_id uuid DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_catalog AS $$
DECLARE v_id uuid; v_n int;
BEGIN
  IF NOT roster_is_officer() THEN
    RAISE EXCEPTION 'Only roster officers can publish a roster for someone else.' USING ERRCODE = '42501';
  END IF;
  IF p_meta IS NULL OR jsonb_typeof(p_meta) <> 'object' THEN RAISE EXCEPTION 'No roster details supplied.'; END IF;
  IF p_duties IS NULL OR jsonb_typeof(p_duties) <> 'array' THEN RAISE EXCEPTION 'No duties supplied.'; END IF;
  v_n := jsonb_array_length(p_duties);
  IF v_n = 0 OR v_n > 400 THEN RAISE EXCEPTION 'A roster must have between 1 and 400 duties (got %).', v_n; END IF;
  IF NULLIF(p_meta->>'period_from', '') IS NULL OR NULLIF(p_meta->>'period_to', '') IS NULL THEN
    RAISE EXCEPTION 'The roster period could not be read from the PDF.';
  END IF;

  INSERT INTO crew_rosters
    (crew_name, crew_code, crew_rank, base, period_from, period_to, total_est_block_mins,
     source_filename, raw_text, source, crew_user_id, source_format, roster_version)
  VALUES
    (p_meta->>'crew_name', p_meta->>'crew_code', p_meta->>'crew_rank', p_meta->>'base',
     (p_meta->>'period_from')::date, (p_meta->>'period_to')::date,
     NULLIF(p_meta->>'total_est_block_mins', '')::int,
     p_meta->>'source_filename', p_meta->>'raw_text', 'officer', p_crew_user_id,
     COALESCE(NULLIF(p_meta->>'source_format', ''), 'arms_table'), NULLIF(p_meta->>'roster_version', ''))
  RETURNING id INTO v_id;

  INSERT INTO roster_duties
    (roster_id, s_no, duty_date, duty_type, flight_number, origin, destination,
     std_local, std_utc, sta_local, sta_utc, block_scheduled_mins, remark, status,
     aircraft_type, route, duty_code, duty_start, duty_end, end_day_offset, layover_station)
  SELECT v_id, x.s_no, x.duty_date, x.duty_type, NULLIF(btrim(x.flight_number), ''),
         NULLIF(btrim(x.origin), ''), NULLIF(btrim(x.destination), ''),
         NULLIF(btrim(x.std_local), ''), NULLIF(btrim(x.std_utc), ''),
         NULLIF(btrim(x.sta_local), ''), NULLIF(btrim(x.sta_utc), ''),
         x.block_scheduled_mins, NULLIF(btrim(x.remark), ''), 'rostered',
         NULLIF(btrim(x.aircraft_type), ''), NULLIF(btrim(x.route), ''), NULLIF(btrim(x.duty_code), ''),
         NULLIF(btrim(x.duty_start), ''), NULLIF(btrim(x.duty_end), ''), COALESCE(x.end_day_offset, 0),
         NULLIF(btrim(x.layover_station), '')
    FROM jsonb_to_recordset(p_duties) AS x(
      s_no int, duty_date date, duty_type text, flight_number text, origin text, destination text,
      std_local text, std_utc text, sta_local text, sta_utc text, block_scheduled_mins int, remark text,
      aircraft_type text, route text, duty_code text, duty_start text, duty_end text,
      end_day_offset smallint, layover_station text);
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION roster_publish(jsonb, jsonb, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION roster_publish(jsonb, jsonb, uuid) TO authenticated;

-- ---------- roster_apply_revision: compare / write the new fields too ----------
-- Same pairing rules as migration 20; a changed report/release time is a 'retimed' change.
DO $mig$
DECLARE v_src text; v_new text;
BEGIN
  SELECT pg_get_functiondef('roster_apply_revision(uuid,jsonb,jsonb,text)'::regprocedure) INTO v_src;
  IF position('n_ac := ' IN v_src) > 0 THEN RETURN; END IF;     -- already patched (re-run)
  v_new := v_src;
  -- 1. new variables
  v_new := replace(v_new, E'  n_std text; n_stdu text; n_sta text; n_stau text; n_blk int; n_rem text;',
    E'  n_std text; n_stdu text; n_sta text; n_stau text; n_blk int; n_rem text;\n  n_ac text; n_rt text; n_dc text; n_ds text; n_de text; n_do smallint; n_ls text;');
  -- 2. read them from the incoming duty
  v_new := replace(v_new, E'    n_rem  := NULLIF(btrim(j->>''remark''), '''');',
    E'    n_rem  := NULLIF(btrim(j->>''remark''), '''');\n    n_ac := NULLIF(btrim(j->>''aircraft_type''), ''''); n_rt := NULLIF(btrim(j->>''route''), '''');\n    n_dc := NULLIF(btrim(j->>''duty_code''), ''''); n_ds := NULLIF(btrim(j->>''duty_start''), '''');\n    n_de := NULLIF(btrim(j->>''duty_end''), ''''); n_do := COALESCE(NULLIF(j->>''end_day_offset'', '''')::smallint, 0);\n    n_ls := NULLIF(btrim(j->>''layover_station''), '''');');
  -- 3. insert path
  v_new := replace(v_new, E'         std_local, std_utc, sta_local, sta_utc, block_scheduled_mins, remark)\n      VALUES\n        (p_roster_id, NULLIF(j->>''s_no'', '''')::int, n_date, n_type, n_flt, n_org, n_dst,\n         n_std, n_stdu, n_sta, n_stau, n_blk, n_rem);',
    E'         std_local, std_utc, sta_local, sta_utc, block_scheduled_mins, remark,\n         aircraft_type, route, duty_code, duty_start, duty_end, end_day_offset, layover_station)\n      VALUES\n        (p_roster_id, NULLIF(j->>''s_no'', '''')::int, n_date, n_type, n_flt, n_org, n_dst,\n         n_std, n_stdu, n_sta, n_stau, n_blk, n_rem,\n         n_ac, n_rt, n_dc, n_ds, n_de, n_do, n_ls);');
  -- 4. unchanged test
  v_new := replace(v_new, E'        o.std_local, o.std_utc, o.sta_local, o.sta_utc, o.block_scheduled_mins, o.remark)\n       IS NOT DISTINCT FROM\n       (n_type, n_date, n_flt, n_org, n_dst, n_std, n_stdu, n_sta, n_stau, n_blk, n_rem) THEN',
    E'        o.std_local, o.std_utc, o.sta_local, o.sta_utc, o.block_scheduled_mins, o.remark,\n        o.aircraft_type, o.route, o.duty_code, o.duty_start, o.duty_end, o.end_day_offset, o.layover_station)\n       IS NOT DISTINCT FROM\n       (n_type, n_date, n_flt, n_org, n_dst, n_std, n_stdu, n_sta, n_stau, n_blk, n_rem,\n        n_ac, n_rt, n_dc, n_ds, n_de, n_do, n_ls) THEN');
  -- 5. retimed classification
  v_new := replace(v_new, E'           IS DISTINCT FROM (n_std, n_stdu, n_sta, n_stau)                      THEN ''retimed''',
    E'           IS DISTINCT FROM (n_std, n_stdu, n_sta, n_stau)                      THEN ''retimed''\n      WHEN (o.duty_start, o.duty_end, o.end_day_offset)\n           IS DISTINCT FROM (n_ds, n_de, n_do)                                  THEN ''retimed''');
  -- 6. update path
  v_new := replace(v_new, E'      block_scheduled_mins = n_blk, remark = n_rem, status = v_status,',
    E'      block_scheduled_mins = n_blk, remark = n_rem, status = v_status,\n      aircraft_type = n_ac, route = n_rt, duty_code = n_dc, duty_start = n_ds, duty_end = n_de,\n      end_day_offset = n_do, layover_station = n_ls,');
  -- 7. roster header: version stamp
  v_new := replace(v_new, E'      raw_text             = COALESCE(NULLIF(p_meta->>''raw_text'', ''''), raw_text)',
    E'      raw_text             = COALESCE(NULLIF(p_meta->>''raw_text'', ''''), raw_text),\n      roster_version       = COALESCE(NULLIF(p_meta->>''roster_version'', ''''), roster_version)');
  IF v_new = v_src OR position('n_ac := ' IN v_new) = 0 OR position('o.aircraft_type' IN v_new) = 0
     OR position('layover_station = n_ls' IN v_new) = 0 OR position('roster_version       =' IN v_new) = 0
     OR position('n_ds, n_de, n_do' IN v_new) = 0 OR position('(n_ds, n_de, n_do)' IN v_new) = 0 THEN
    RAISE EXCEPTION 'Migration 36: could not patch roster_apply_revision (the function differs from migration 20). Nothing was changed.';
  END IF;
  EXECUTE v_new;
END $mig$;

-- ---------- calendar feed: carry the duty window ----------
DROP FUNCTION IF EXISTS cal_feed(text);
CREATE OR REPLACE FUNCTION cal_feed(p_token text)
RETURNS TABLE (crew_name text, duty_id uuid, duty_date date, duty_type text, flight_number text, origin text,
               destination text, std_local text, std_utc text, sta_local text, sta_utc text, remark text,
               status text, updated_at timestamptz,
               duty_start text, duty_end text, end_day_offset smallint, route text, layover_station text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  SELECT COALESCE(NULLIF(btrim(p.crew_name), ''), p.full_name), d.id, d.duty_date, d.duty_type, d.flight_number,
         d.origin, d.destination, d.std_local, d.std_utc, d.sta_local, d.sta_utc, d.remark, d.status,
         COALESCE(d.last_changed_at, d.created_at),
         d.duty_start, d.duty_end, d.end_day_offset, d.route, d.layover_station
    FROM calendar_tokens t
    JOIN profiles p ON p.id = t.user_id AND p.blocked IS NOT TRUE
    JOIN crew_rosters r ON r.crew_user_id = t.user_id
    JOIN roster_duties d ON d.roster_id = r.id
   WHERE t.token = p_token AND length(p_token) >= 20
     AND d.duty_date BETWEEN current_date - 60 AND current_date + 200
   ORDER BY d.duty_date, COALESCE(d.duty_start, d.std_local) NULLS LAST;
$$;
REVOKE ALL ON FUNCTION cal_feed(text) FROM PUBLIC, anon, authenticated;

-- ---------- Roster Desk crew list: add the staff number (grid rosters identify crew by Staff ID) ----------
DROP FUNCTION IF EXISTS roster_desk_crew();
CREATE OR REPLACE FUNCTION roster_desk_crew()
RETURNS TABLE(user_id uuid, display_name text, crew_position text, crew_code text, roster_count integer,
              latest_from date, latest_to date, staff_number text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE v_tenant uuid := guestora_resolve_tenant_id();
BEGIN
  IF NOT roster_is_officer() THEN
    RAISE EXCEPTION 'Roster desk is for roster officers only.' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT p.id,
         COALESCE(NULLIF(btrim(p.crew_name), ''), NULLIF(btrim(p.full_name), ''), 'Unnamed crew'),
         p.position, p.crew_code, COALESCE(r.cnt, 0)::int, r.latest_from, r.latest_to,
         (SELECT d.staff_number FROM crew_directory d
           WHERE d.user_id = p.id AND d.tenant_id = v_tenant AND d.archived_at IS NULL LIMIT 1)
    FROM profiles p
    LEFT JOIN LATERAL (
      SELECT count(*) AS cnt,
             (array_agg(cr.period_from ORDER BY cr.period_to DESC NULLS LAST))[1] AS latest_from,
             max(cr.period_to) AS latest_to
        FROM crew_rosters cr WHERE cr.crew_user_id = p.id AND cr.tenant_id = v_tenant
    ) r ON true
   WHERE p.tenant_id = v_tenant AND p.user_class = 'airline' AND p.blocked IS NOT TRUE
     AND officer_user_ok(p.id)
   ORDER BY 2;
END $$;
REVOKE ALL ON FUNCTION roster_desk_crew() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION roster_desk_crew() TO authenticated;

DO $$ BEGIN RAISE NOTICE 'Migration 36 verified: calendar-grid rosters ready.'; END $$;
