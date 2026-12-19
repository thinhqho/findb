-- =====================================================================
-- Align an existing database with FDB-ADR-9, FDB-ADR-42 and FDB-ADR-44 (FDB-TASK-2); English catalogue (FDB-ADR-16)
--   1. Source priority manual 0, finlens 1, widata 2 (gov.source, valuation-core data contract).
--   2. Per-value provenance: fin.statement_value.source_id, fin.financial_statement.field_source and
--      from_restatement, audit status 'unknown'; existing rows are filled in with their statement's source;
--      FinLens rows (FinLens gives no audit status) are set to unknown.
--   3. Statement loading, resolution (stg) and analysis (mart) objects as in sql/06 and sql/07, including the
--      availability dates of FDB-ADR-44 and the provenance columns of mart.valuation_daily.
--   4. English catalogue comments, as in sql/08.
--   5. Rebuild of stored derived data: mart.price_adjusted and mart.valuation_daily over its stored range.
-- A new database gets all of this from sql/0*.sql. Re-runnable: a second run changes no stored source data.
-- Applying it to the RDS database requires Thinh's approval. It locks the fin and mart tables it alters for the
-- whole transaction and writes one gov.change_log row per filled-in row: check the row counts and pause ingestion.
-- =====================================================================
BEGIN;
SET LOCAL app.actor = 'migration:2026-12-19_finlens_first_priority';
SET LOCAL app.reason = 'FDB-TASK-2: FDB-ADR-9 source priority, FDB-ADR-42 per-value provenance, FDB-ADR-44 availability dates';

-- ---------- 1. Source priority ----------
DO $$ BEGIN
  IF (SELECT count(*) FROM gov.source WHERE source_id IN ('manual','finlens','widata')) <> 3 THEN
    RAISE EXCEPTION 'gov.source must contain manual, finlens and widata';
  END IF;
  IF EXISTS (SELECT 1 FROM gov.source WHERE source_id NOT IN ('manual','finlens','widata') AND analysis_priority IN (0, 1, 2)) THEN
    RAISE EXCEPTION 'another source holds priority 0, 1 or 2';
  END IF;
END $$;
-- analysis_priority is UNIQUE and not deferrable: move the rows that change to negative values first.
UPDATE gov.source s SET analysis_priority = -1 - t.priority
FROM (VALUES ('manual', 0), ('finlens', 1), ('widata', 2)) AS t(source_id, priority)
WHERE s.source_id = t.source_id AND s.analysis_priority <> t.priority;
UPDATE gov.source SET analysis_priority = -1 - analysis_priority
WHERE source_id IN ('manual','finlens','widata') AND analysis_priority < 0;

UPDATE gov.data_contract
SET spec = jsonb_set(spec, '{source_priority}', '["manual", "finlens", "widata"]')
WHERE contract_id = 'valuation-core'
  AND spec->'source_priority' IS DISTINCT FROM '["manual", "finlens", "widata"]'::jsonb;

-- ---------- 2. Provenance columns ----------
ALTER TABLE fin.financial_statement DROP CONSTRAINT IF EXISTS financial_statement_audit_status_check;
ALTER TABLE fin.financial_statement ADD CONSTRAINT financial_statement_audit_status_check
  CHECK (audit_status IN ('unknown','unaudited','reviewed','audited'));
ALTER TABLE fin.financial_statement ALTER COLUMN audit_status SET DEFAULT 'unknown';

ALTER TABLE fin.financial_statement ADD COLUMN IF NOT EXISTS field_source jsonb NOT NULL DEFAULT '{}';
ALTER TABLE fin.financial_statement ADD COLUMN IF NOT EXISTS from_restatement boolean NOT NULL DEFAULT false;
UPDATE fin.financial_statement s
SET field_source = (SELECT COALESCE(jsonb_object_agg(f, s.source_id), '{}') FROM unnest(ARRAY['period_start','period_end','period_basis','template','audit_status','published_date']) f
                    WHERE to_jsonb(s)->>f IS NOT NULL AND NOT (f = 'audit_status' AND s.audit_status = 'unknown'))
WHERE s.field_source = '{}';

-- FinLens gives no audit status: an existing FinLens value is the old default
UPDATE fin.financial_statement SET audit_status = 'unknown', field_source = field_source - 'audit_status'
WHERE source_id = 'finlens' AND audit_status <> 'unknown';

ALTER TABLE fin.statement_value ADD COLUMN IF NOT EXISTS source_id text REFERENCES gov.source;
UPDATE fin.statement_value v SET source_id = s.source_id
FROM fin.financial_statement s WHERE s.statement_id = v.statement_id AND v.source_id IS NULL;
ALTER TABLE fin.statement_value ALTER COLUMN source_id SET NOT NULL;

ALTER TABLE mart.valuation_daily ADD COLUMN IF NOT EXISTS price_source text;
ALTER TABLE mart.valuation_daily ADD COLUMN IF NOT EXISTS shares_source text;
ALTER TABLE mart.valuation_daily ADD COLUMN IF NOT EXISTS dividend_sources text[];
ALTER TABLE mart.valuation_daily ADD COLUMN IF NOT EXISTS value_sources jsonb;

-- ---------- 3. Statement loading, resolution and analysis ----------
CREATE OR REPLACE FUNCTION stg.statement_header_fields() RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT ARRAY['period_start','period_end','period_basis','template','audit_status','published_date']
$$;

CREATE OR REPLACE FUNCTION stg.core_only_payload_keys() RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT ARRAY['version_no','known_at','from_restatement','field_sources','value_sources']
$$;

CREATE OR REPLACE FUNCTION stg.next_statement_version(p_payload jsonb, p_source text) RETURNS smallint
LANGUAGE plpgsql AS $$
DECLARE v_ver smallint;
BEGIN
  SELECT COALESCE(max(version_no), 0) + 1 INTO v_ver FROM fin.financial_statement
   WHERE issuer_id = (p_payload->>'issuer_id')::bigint AND fiscal_year = (p_payload->>'fiscal_year')::smallint
     AND fiscal_period = p_payload->>'fiscal_period' AND scope = p_payload->>'scope' AND source_id = p_source;
  -- phiên bản cũ của cùng nguồn: đánh dấu đã bị thay (không xoá)
  UPDATE fin.financial_statement SET superseded_at = now()
   WHERE issuer_id = (p_payload->>'issuer_id')::bigint AND fiscal_year = (p_payload->>'fiscal_year')::smallint
     AND fiscal_period = p_payload->>'fiscal_period' AND scope = p_payload->>'scope' AND source_id = p_source
     AND superseded_at IS NULL;
  RETURN v_ver;
END $$;

CREATE OR REPLACE FUNCTION stg.insert_statement(p_payload jsonb, p_source text, p_batch bigint, p_raw bigint) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE v_id bigint; v_ver smallint;
BEGIN
  IF p_source = 'manual' THEN RAISE EXCEPTION 'source manual is written only by conflict resolution'; END IF;
  v_ver := stg.next_statement_version(p_payload, p_source);
  INSERT INTO fin.financial_statement (issuer_id, fiscal_year, fiscal_period, period_start, period_end, scope, period_basis,
         audit_status, template, source_id, version_no, published_date, batch_id, raw_id, field_source)
  VALUES ((p_payload->>'issuer_id')::bigint, (p_payload->>'fiscal_year')::smallint, p_payload->>'fiscal_period',
          (p_payload->>'period_start')::date, (p_payload->>'period_end')::date, p_payload->>'scope', p_payload->>'period_basis',
          COALESCE(NULLIF(p_payload->>'audit_status', 'unknown'), 'unknown'), p_payload->>'template', p_source, v_ver,
          (p_payload->>'published_date')::date, p_batch, p_raw,
          (SELECT COALESCE(jsonb_object_agg(f, p_source), '{}') FROM unnest(stg.statement_header_fields()) f
            WHERE p_payload->>f IS NOT NULL AND NOT (f = 'audit_status' AND p_payload->>f = 'unknown')))
  RETURNING statement_id INTO v_id;
  INSERT INTO fin.statement_value (statement_id, line_item_id, value, source_id)
  SELECT v_id, key::int, value::numeric, p_source FROM jsonb_each_text(p_payload->'values');
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION stg.insert_resolved_statement(p_payload jsonb, p_source text, p_batch bigint, p_raw bigint) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE v_id bigint; v_ver smallint;
BEGIN
  v_ver := stg.next_statement_version(p_payload, p_source);
  INSERT INTO fin.financial_statement (issuer_id, fiscal_year, fiscal_period, period_start, period_end, scope, period_basis,
         audit_status, template, source_id, version_no, published_date, batch_id, raw_id, field_source, from_restatement)
  VALUES ((p_payload->>'issuer_id')::bigint, (p_payload->>'fiscal_year')::smallint, p_payload->>'fiscal_period',
          (p_payload->>'period_start')::date, (p_payload->>'period_end')::date, p_payload->>'scope', p_payload->>'period_basis',
          COALESCE(NULLIF(p_payload->>'audit_status', 'unknown'), 'unknown'), p_payload->>'template', p_source, v_ver,
          (p_payload->>'published_date')::date, p_batch, p_raw,
          (SELECT COALESCE(jsonb_object_agg(f, COALESCE(p_payload->'field_sources'->>f, p_source)), '{}')
             FROM unnest(stg.statement_header_fields()) f
            WHERE p_payload->>f IS NOT NULL AND NOT (f = 'audit_status' AND p_payload->>f = 'unknown')),
          COALESCE((p_payload->>'from_restatement')::boolean, false))
  RETURNING statement_id INTO v_id;
  INSERT INTO fin.statement_value (statement_id, line_item_id, value, source_id)
  SELECT v_id, key::int, value::numeric, COALESCE(p_payload->'value_sources'->>key, p_source) FROM jsonb_each_text(p_payload->'values');
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION stg.statement_payload(p_statement_id bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('issuer_id', s.issuer_id, 'fiscal_year', s.fiscal_year, 'fiscal_period', s.fiscal_period,
           'scope', s.scope, 'period_start', s.period_start, 'period_end', s.period_end, 'period_basis', s.period_basis,
           'template', s.template, 'audit_status', NULLIF(s.audit_status, 'unknown'), 'published_date', s.published_date,
           'field_sources', s.field_source, 'version_no', s.version_no, 'known_at', s.known_at, 'from_restatement', s.from_restatement,
           'values', (SELECT jsonb_object_agg(v.line_item_id::text, v.value) FROM fin.statement_value v WHERE v.statement_id = s.statement_id),
           'value_sources', (SELECT jsonb_object_agg(v.line_item_id::text, v.source_id) FROM fin.statement_value v WHERE v.statement_id = s.statement_id))
  FROM fin.financial_statement s WHERE s.statement_id = p_statement_id
$$;

CREATE OR REPLACE FUNCTION stg.promote_statements(p_batch_id bigint DEFAULT NULL)
RETURNS TABLE (promoted int, quarantined int) LANGUAGE plpgsql AS $$
DECLARE r stg.staging_record; o record; d record; n_prom int := 0; n_quar int := 0; v_conflict bigint; found_conflict boolean;
BEGIN
  FOR r IN SELECT * FROM stg.staging_record
           WHERE dataset = 'financial_statement' AND status = 'pending' AND (p_batch_id IS NULL OR batch_id = p_batch_id)
           ORDER BY staging_id FOR UPDATE LOOP
    -- keys written only by stg.statement_payload for a core version withdrawn to quarantine (version and provenance,
    -- FDB-ADR-42, FDB-ADR-44) are dropped from a loaded record, so stg.finalize_statement can trust them
    IF r.payload ?| stg.core_only_payload_keys() THEN
      r.payload := r.payload - stg.core_only_payload_keys();
      UPDATE stg.staging_record SET payload = r.payload WHERE staging_id = r.staging_id;
    END IF;
    IF EXISTS (SELECT 1 FROM gov.source_conflict WHERE dataset = 'financial_statement' AND record_key = r.record_key AND status = 'open') THEN
      UPDATE stg.staging_record SET status = 'quarantined', status_reason = 'xung đột đang mở', updated_at = now() WHERE staging_id = r.staging_id;
      n_quar := n_quar + 1; CONTINUE;
    END IF;
    found_conflict := false;
    -- so với phiên bản hiện hành của nguồn khác, từng chỉ tiêu có ở cả hai
    FOR o IN SELECT s.statement_id, s.source_id, s.batch_id, s.period_basis FROM fin.financial_statement s
             WHERE s.issuer_id = (r.record_key->>'issuer_id')::bigint AND s.fiscal_year = (r.record_key->>'fiscal_year')::smallint
               AND s.fiscal_period = r.record_key->>'fiscal_period' AND s.scope = r.record_key->>'scope'
               AND s.source_id <> r.source_id AND s.superseded_at IS NULL LOOP
      FOR d IN SELECT m.key AS li, m.value::numeric AS mine, v.value AS other
               FROM jsonb_each_text(r.payload->'values') m
               JOIN fin.statement_value v ON v.statement_id = o.statement_id AND v.line_item_id = m.key::int
               JOIN fin.line_item li ON li.line_item_id = m.key::int
               -- flow items are compared only between versions with the same period basis
               WHERE (li.measure = 'stock' OR r.payload->>'period_basis' = o.period_basis)
                 AND NOT gov.within_tolerance('financial_statement', 'line_item:' || m.key, m.value::numeric, v.value) LOOP
        found_conflict := true;
        INSERT INTO gov.source_conflict (dataset, record_key, field, values_by_source)
        VALUES ('financial_statement', r.record_key, 'line_item:' || d.li,
                jsonb_build_object(r.source_id, d.mine, o.source_id, d.other))
        ON CONFLICT (dataset, record_key, field) WHERE status = 'open'
        DO UPDATE SET values_by_source = gov.source_conflict.values_by_source || EXCLUDED.values_by_source
        RETURNING conflict_id INTO v_conflict;
        PERFORM gov.raise_alert('source_conflict', v_conflict, format('BCTC %s: chỉ tiêu %s lệch giữa nguồn', r.record_key, d.li));
      END LOOP;
      IF found_conflict THEN
        -- rút BCTC của nguồn kia khỏi lõi về khu cách ly
        INSERT INTO stg.staging_record (batch_id, source_id, dataset, record_key, payload, status, status_reason)
        VALUES (o.batch_id, o.source_id, 'financial_statement', r.record_key, stg.statement_payload(o.statement_id),
                'quarantined', 'rút khỏi lõi do nguồn ' || r.source_id || ' lệch');
        PERFORM set_config('app.operation', 'WITHDRAW', true);
        PERFORM set_config('app.reason', 'xung đột với nguồn ' || r.source_id, true);
        DELETE FROM fin.financial_statement WHERE statement_id = o.statement_id;
        PERFORM set_config('app.operation', '', true);
        PERFORM set_config('app.reason', '', true);
      END IF;
    END LOOP;
    IF found_conflict THEN
      UPDATE stg.staging_record SET status = 'quarantined', status_reason = 'lệch vượt ngưỡng', updated_at = now() WHERE staging_id = r.staging_id;
      n_quar := n_quar + 1;
    ELSE
      PERFORM stg.insert_statement(r.payload, r.source_id, r.batch_id, r.raw_id);
      UPDATE stg.staging_record SET status = 'promoted', updated_at = now() WHERE staging_id = r.staging_id;
      n_prom := n_prom + 1;
    END IF;
  END LOOP;
  RETURN QUERY SELECT n_prom, n_quar;
END $$;

CREATE OR REPLACE FUNCTION stg.statement_candidates(p_key jsonb)
RETURNS TABLE (staging_id bigint, source_id text, pr smallint, payload jsonb) LANGUAGE sql STABLE AS $$
  SELECT DISTINCT ON (s.source_id) s.staging_id, s.source_id, g.analysis_priority, s.payload
  FROM stg.staging_record s JOIN gov.source g USING (source_id)
  WHERE s.dataset = 'financial_statement' AND s.record_key = p_key AND s.status = 'quarantined'
  ORDER BY s.source_id, s.staging_id DESC
$$;

CREATE OR REPLACE FUNCTION stg.finalize_statement(p_key jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE final jsonb := p_key; fsrc jsonb := '{}'; vals jsonb := '{}'; vsrc jsonb := '{}'; f text; v text; src text;
        k record; one_src text; n_src int; base stg.staging_record; restated boolean;
BEGIN
  -- published date: only the record's own source's date, set below (FDB-ADR-44)
  FOREACH f IN ARRAY array_remove(stg.statement_header_fields(), 'published_date') LOOP
    SELECT c.payload->>f, COALESCE(CASE WHEN c.source_id = 'manual' THEN c.payload->'field_sources'->>f END, c.source_id) INTO v, src
    FROM stg.statement_candidates(p_key) c
    WHERE c.payload->>f IS NOT NULL AND NOT (f = 'audit_status' AND c.payload->>f = 'unknown')
    ORDER BY c.pr LIMIT 1;
    IF v IS NOT NULL THEN
      final := final || jsonb_build_object(f, v);
      fsrc := fsrc || jsonb_build_object(f, src);
    END IF;
  END LOOP;

  SELECT COALESCE(jsonb_object_agg(x.li, x.val), '{}'), COALESCE(jsonb_object_agg(x.li, x.src), '{}') INTO vals, vsrc
  FROM (SELECT DISTINCT ON (e.key) e.key AS li, e.value AS val,
               COALESCE(CASE WHEN c.source_id = 'manual' THEN c.payload->'value_sources'->>e.key END, c.source_id) AS src
        FROM stg.statement_candidates(p_key) c CROSS JOIN LATERAL jsonb_each(c.payload->'values') e
        JOIN fin.line_item li ON li.line_item_id = e.key::int
        WHERE li.measure = 'stock' OR c.payload->>'period_basis' = final->>'period_basis'
        ORDER BY e.key, c.pr) x;

  FOR k IN SELECT field, resolution, chosen_source, resolved_value, values_by_source FROM gov.source_conflict
           WHERE dataset = 'financial_statement' AND record_key = p_key AND status = 'resolved' AND NOT finalized LOOP
    -- a resolved flow value must be on the record's period basis
    IF EXISTS (SELECT 1 FROM fin.line_item li, stg.statement_candidates(p_key) c
               WHERE li.line_item_id = split_part(k.field, ':', 2)::int AND li.measure = 'flow'
                 AND k.values_by_source ? c.source_id AND c.payload->>'period_basis' IS DISTINCT FROM final->>'period_basis') THEN
      RAISE EXCEPTION 'conflict on % of % is on a different period basis than the resolved record (%)', k.field, p_key, final->>'period_basis';
    END IF;
    vals := vals || jsonb_build_object(split_part(k.field, ':', 2),
            CASE WHEN k.resolution = 'manual_value' THEN to_jsonb(k.resolved_value) ELSE k.values_by_source->k.chosen_source END);
    vsrc := vsrc || jsonb_build_object(split_part(k.field, ':', 2),
            CASE WHEN k.resolution = 'manual_value' THEN 'manual' ELSE k.chosen_source END);
  END LOOP;

  -- FDB-ADR-44: a record holding values of a restated version (its source already had an earlier version of the
  -- period) is dated like a later version, by the date findb received it (mart.statement_availability)
  SELECT bool_or(c.source_id = 'manual' AND COALESCE((c.payload->>'from_restatement')::boolean, false)
                 OR c.source_id <> 'manual' AND (
                      COALESCE((c.payload->>'version_no')::int, 1) > 1
                      OR (c.payload->>'version_no' IS NULL AND (
                            EXISTS (SELECT 1 FROM fin.financial_statement f
                                    WHERE f.source_id = c.source_id AND f.issuer_id = (p_key->>'issuer_id')::bigint
                                      AND f.fiscal_year = (p_key->>'fiscal_year')::smallint
                                      AND f.fiscal_period = p_key->>'fiscal_period' AND f.scope = p_key->>'scope')
                            OR EXISTS (SELECT 1 FROM stg.staging_record e
                                       WHERE e.dataset = 'financial_statement' AND e.source_id = c.source_id
                                         AND e.record_key = p_key AND e.staging_id < c.staging_id AND e.status = 'promoted')))))
    INTO restated
  FROM stg.statement_candidates(p_key) c
  WHERE c.source_id IN (SELECT value FROM jsonb_each_text(vsrc) UNION SELECT value FROM jsonb_each_text(fsrc));

  SELECT count(DISTINCT x), max(x) INTO n_src, one_src
  FROM (SELECT value AS x FROM jsonb_each_text(vsrc) UNION ALL SELECT value FROM jsonb_each_text(fsrc)) u;
  final := final || jsonb_build_object('values', vals, 'value_sources', vsrc, 'field_sources', fsrc,
                                       'from_restatement', COALESCE(restated, false));

  IF n_src = 1 AND one_src <> 'manual' THEN
    SELECT s.* INTO base FROM stg.staging_record s JOIN stg.statement_candidates(p_key) c USING (staging_id) WHERE c.source_id = one_src;
    -- a record from one source keeps that source's own published date; a combined record has none of its own and is
    -- dated by mart.statement_availability (FDB-ADR-44)
    IF base.payload->>'published_date' IS NOT NULL THEN
      final := final || jsonb_build_object('published_date', base.payload->>'published_date');
      fsrc := fsrc || jsonb_build_object('published_date', one_src);
      final := final || jsonb_build_object('field_sources', fsrc);
    END IF;
    PERFORM stg.insert_resolved_statement(final, one_src, base.batch_id, base.raw_id);
  ELSE
    PERFORM stg.insert_resolved_statement(final, 'manual', NULL, NULL);
  END IF;
  UPDATE stg.staging_record SET status = CASE WHEN staging_id = base.staging_id THEN 'promoted' ELSE 'rejected' END,
         status_reason = 'xung đột đã giải quyết', updated_at = now()
   WHERE dataset = 'financial_statement' AND record_key = p_key AND status = 'quarantined';
END $$;

DROP FUNCTION IF EXISTS mart.valuation_on(date);
DROP FUNCTION IF EXISTS mart.fundamentals_asof(date);
DROP FUNCTION IF EXISTS mart.quarter_values_asof(date);
DROP FUNCTION IF EXISTS mart.statement_asof(date);
DROP FUNCTION IF EXISTS mart.statement_value_asof(date);
DROP VIEW IF EXISTS mart.statement_availability;
DROP FUNCTION IF EXISTS mart.widata_original(bigint, smallint, text, text);

-- ---------- Point-in-time financial statements, per value (FDB-ADR-9, FDB-ADR-42, FDB-ADR-44) ----------
-- WiData's original (first) version of each period: its published date and audit status (FDB-ADR-44). Taken from
-- WiData's version 1 in the core; when the core has none (for example after a withdrawal to quarantine), from the
-- first WiData record staged for the period, whatever its status: a rejected record still holds the date WiData
-- first gave. Never from a later WiData version, so the result does not change when WiData restates.
CREATE OR REPLACE VIEW mart.widata_original AS
WITH core AS (
  SELECT f.issuer_id, f.fiscal_year, f.fiscal_period, f.scope, f.published_date, f.audit_status
  FROM fin.financial_statement f WHERE f.source_id = 'widata' AND f.version_no = 1),
staged AS (
  SELECT DISTINCT ON (r.record_key)
         (r.record_key->>'issuer_id')::bigint AS issuer_id, (r.record_key->>'fiscal_year')::smallint AS fiscal_year,
         r.record_key->>'fiscal_period' AS fiscal_period, r.record_key->>'scope' AS scope,
         (r.payload->>'published_date')::date AS published_date,
         COALESCE(NULLIF(r.payload->>'audit_status', ''), 'unknown') AS audit_status
  FROM stg.staging_record r
  WHERE r.dataset = 'financial_statement' AND r.source_id = 'widata'
  ORDER BY r.record_key, r.staging_id)
SELECT * FROM core
UNION ALL
SELECT st.* FROM staged st
WHERE NOT EXISTS (SELECT 1 FROM core c WHERE c.issuer_id = st.issuer_id AND c.fiscal_year = st.fiscal_year
                    AND c.fiscal_period = st.fiscal_period AND c.scope = st.scope);

-- Date the market knew each statement version (FDB-ADR-44):
--   * its own published date;
--   * else, for a source's first version of the period, the published date of WiData's original version;
--   * else, for a first version, period end + the regulatory deadline (the latest applicable deadline when the
--     audit status is unknown);
--   * a later version (restatement), or a resolved record holding values of one, without its own published date:
--     the date findb received it (known_at, as a date in Vietnam time).
-- An unknown audit status falls back to WiData's original version. available_basis names the rule used;
-- the *_source columns name the source of each field used (FDB-ADR-42).
CREATE OR REPLACE VIEW mart.statement_availability AS
WITH h AS (
  SELECT s.*,
         COALESCE(s.published_date, CASE WHEN s.version_no = 1 AND NOT s.from_restatement THEN wo.published_date END) AS published_date_used,
         CASE WHEN s.published_date IS NOT NULL THEN COALESCE(s.field_source->>'published_date', s.source_id)
              WHEN s.version_no = 1 AND NOT s.from_restatement AND wo.published_date IS NOT NULL THEN 'widata' END AS published_date_source,
         CASE WHEN s.audit_status <> 'unknown' THEN s.audit_status ELSE COALESCE(wo.audit_status, 'unknown') END AS audit_status_used,
         CASE WHEN s.audit_status <> 'unknown' THEN COALESCE(s.field_source->>'audit_status', s.source_id)
              WHEN wo.audit_status <> 'unknown' THEN 'widata' END AS audit_status_source
  FROM fin.financial_statement s
  LEFT JOIN mart.widata_original wo
         ON s.source_id <> 'widata' AND wo.issuer_id = s.issuer_id AND wo.fiscal_year = s.fiscal_year
        AND wo.fiscal_period = s.fiscal_period AND wo.scope = s.scope
),
d AS (
  SELECT h.*, h.period_end + (
           SELECT dl.days_after_period_end FROM fin.disclosure_deadline dl
           WHERE dl.period_kind = CASE WHEN h.fiscal_period LIKE 'Q%' THEN 'quarter' WHEN h.fiscal_period LIKE 'H%' THEN 'half_year' ELSE 'year' END
             AND dl.scope = h.scope AND dl.valid_from <= h.period_end AND (dl.valid_to IS NULL OR dl.valid_to > h.period_end)
             AND (NOT dl.reviewed OR h.audit_status_used IN ('reviewed','unknown'))
           ORDER BY dl.valid_from DESC, dl.days_after_period_end DESC LIMIT 1) AS deadline_date
  FROM h
)
SELECT d.*,
       CASE WHEN d.published_date IS NOT NULL THEN 'published_date'
            WHEN d.version_no > 1 OR d.from_restatement THEN 'known_at'
            WHEN d.published_date_used IS NOT NULL THEN 'widata_original'
            WHEN d.deadline_date IS NOT NULL THEN 'deadline' END AS available_basis,
       CASE WHEN d.published_date IS NOT NULL THEN d.published_date
            WHEN d.version_no > 1 OR d.from_restatement THEN (d.known_at AT TIME ZONE 'Asia/Ho_Chi_Minh')::date
            ELSE COALESCE(d.published_date_used, d.deadline_date) END AS available_from
FROM d;

-- Each line item of each (issuer, year, period, scope) at p_date: among the latest version of each source known
-- at p_date, the value of the highest-priority source that has it, with that value's source
CREATE OR REPLACE FUNCTION mart.statement_value_asof(p_date date)
RETURNS TABLE (issuer_id bigint, fiscal_year smallint, fiscal_period text, scope text, period_end date, period_basis text,
               line_item_id integer, code text, measure text, value numeric, source_id text, statement_id bigint,
               available_from date)
LANGUAGE sql STABLE AS $$
  WITH st AS (
    SELECT DISTINCT ON (a.issuer_id, a.fiscal_year, a.fiscal_period, a.scope, a.source_id)
           a.statement_id, a.issuer_id, a.fiscal_year, a.fiscal_period, a.scope, a.period_end, a.period_basis,
           a.available_from, g.analysis_priority
    FROM mart.statement_availability a JOIN gov.source g USING (source_id)
    WHERE a.available_from <= p_date
    ORDER BY a.issuer_id, a.fiscal_year, a.fiscal_period, a.scope, a.source_id, a.version_no DESC)
  SELECT DISTINCT ON (st.issuer_id, st.fiscal_year, st.fiscal_period, st.scope, v.line_item_id)
         st.issuer_id, st.fiscal_year, st.fiscal_period, st.scope, st.period_end, st.period_basis,
         v.line_item_id, li.code, li.measure, v.value, v.source_id, st.statement_id, st.available_from
  FROM st JOIN fin.statement_value v USING (statement_id) JOIN fin.line_item li USING (line_item_id)
  ORDER BY st.issuer_id, st.fiscal_year, st.fiscal_period, st.scope, v.line_item_id, st.analysis_priority
$$;

-- Header of each (issuer, year, period, scope) at p_date: each field from the highest-priority source that gives
-- it; field_source names the source of each field
CREATE OR REPLACE FUNCTION mart.statement_asof(p_date date)
RETURNS TABLE (issuer_id bigint, fiscal_year smallint, fiscal_period text, scope text, period_end date, period_basis text,
               audit_status text, published_date date, available_from date, field_source jsonb)
LANGUAGE sql STABLE AS $$
  WITH st AS (
    SELECT DISTINCT ON (a.issuer_id, a.fiscal_year, a.fiscal_period, a.scope, a.source_id) a.*, g.analysis_priority AS pr
    FROM mart.statement_availability a JOIN gov.source g USING (source_id)
    WHERE a.available_from <= p_date
    ORDER BY a.issuer_id, a.fiscal_year, a.fiscal_period, a.scope, a.source_id, a.version_no DESC),
  h AS (
    SELECT st.issuer_id, st.fiscal_year, st.fiscal_period, st.scope,
           (array_agg(st.period_end ORDER BY st.pr))[1] AS period_end,
           (array_agg(COALESCE(st.field_source->>'period_end', st.source_id) ORDER BY st.pr))[1] AS period_end_src,
           (array_agg(st.period_basis ORDER BY st.pr))[1] AS period_basis,
           (array_agg(COALESCE(st.field_source->>'period_basis', st.source_id) ORDER BY st.pr))[1] AS period_basis_src,
           (array_agg(st.audit_status_used ORDER BY st.pr) FILTER (WHERE st.audit_status_used <> 'unknown'))[1] AS audit_status,
           (array_agg(st.audit_status_source ORDER BY st.pr) FILTER (WHERE st.audit_status_used <> 'unknown'))[1] AS audit_status_src,
           (array_agg(st.published_date_used ORDER BY st.pr) FILTER (WHERE st.published_date_used IS NOT NULL))[1] AS published_date,
           (array_agg(st.published_date_source ORDER BY st.pr) FILTER (WHERE st.published_date_used IS NOT NULL))[1] AS published_date_src,
           (array_agg(st.available_from ORDER BY st.pr))[1] AS available_from
    FROM st GROUP BY st.issuer_id, st.fiscal_year, st.fiscal_period, st.scope)
  SELECT h.issuer_id, h.fiscal_year, h.fiscal_period, h.scope, h.period_end, h.period_basis,
         COALESCE(h.audit_status, 'unknown'), h.published_date, h.available_from,
         jsonb_strip_nulls(jsonb_build_object('period_end', h.period_end_src, 'period_basis', h.period_basis_src,
                                              'audit_status', h.audit_status_src, 'published_date', h.published_date_src))
  FROM h
$$;

-- Discrete quarterly values at p_date, per value: a year-to-date figure is turned into a quarter by subtracting the
-- year-to-date total of the previous quarter, built from Q1 whatever the basis of each quarter's value; a missing
-- Q4 is derived from the full year (column derived). sources lists every source that the value was computed from.
CREATE OR REPLACE FUNCTION mart.quarter_values_asof(p_date date)
RETURNS TABLE (issuer_id bigint, scope text, fiscal_year smallint, quarter int, qidx int, line_item_id integer,
               code text, measure text, value numeric, derived boolean, available_from date, sources text[])
LANGUAGE sql STABLE AS $$
  WITH RECURSIVE sv AS (SELECT * FROM mart.statement_value_asof(p_date)),
  q AS (
    SELECT sv.issuer_id, sv.scope, sv.fiscal_year, substr(sv.fiscal_period, 2)::int AS quarter, sv.period_basis,
           sv.available_from, sv.line_item_id, sv.code, sv.measure, sv.value, sv.source_id
    FROM sv WHERE sv.fiscal_period IN ('Q1','Q2','Q3','Q4')),
  cum AS (   -- year-to-date total of flow items
    SELECT q.issuer_id, q.scope, q.fiscal_year, q.line_item_id, q.quarter, q.value AS total, ARRAY[q.source_id] AS srcs
    FROM q WHERE q.measure = 'flow' AND (q.quarter = 1 OR q.period_basis = 'ytd')
    UNION ALL
    SELECT q.issuer_id, q.scope, q.fiscal_year, q.line_item_id, q.quarter, c.total + q.value, c.srcs || q.source_id
    FROM cum c JOIN q ON q.issuer_id = c.issuer_id AND q.scope = c.scope AND q.fiscal_year = c.fiscal_year
                     AND q.line_item_id = c.line_item_id AND q.quarter = c.quarter + 1
    WHERE q.measure = 'flow' AND q.period_basis = 'discrete'),
  disc AS (
    SELECT q.issuer_id, q.scope, q.fiscal_year, q.quarter, q.line_item_id, q.code, q.measure, q.available_from,
           CASE WHEN q.measure = 'flow' AND q.period_basis = 'ytd' AND q.quarter > 1 THEN q.value - p.total ELSE q.value END AS value,
           CASE WHEN q.measure = 'flow' AND q.period_basis = 'ytd' AND q.quarter > 1 THEN q.source_id || p.srcs ELSE ARRAY[q.source_id] END AS srcs
    FROM q LEFT JOIN cum p ON p.issuer_id = q.issuer_id AND p.scope = q.scope AND p.fiscal_year = q.fiscal_year
                          AND p.line_item_id = q.line_item_id AND p.quarter = q.quarter - 1
    WHERE NOT (q.measure = 'flow' AND q.period_basis = 'ytd' AND q.quarter > 1 AND p.total IS NULL)),
  fy AS (
    SELECT sv.issuer_id, sv.scope, sv.fiscal_year, sv.available_from, sv.line_item_id, sv.code, sv.measure, sv.value, sv.source_id
    FROM sv WHERE sv.fiscal_period = 'FY'),
  q4 AS (
    SELECT fy.issuer_id, fy.scope, fy.fiscal_year, 4 AS quarter, fy.line_item_id, fy.code, fy.measure, fy.available_from,
           CASE WHEN fy.measure = 'flow' THEN fy.value - x.total ELSE fy.value END AS value,
           CASE WHEN fy.measure = 'flow' THEN fy.source_id || x.srcs ELSE ARRAY[fy.source_id] END AS srcs
    FROM fy
    CROSS JOIN LATERAL (
      SELECT sum(d.value) AS total, count(DISTINCT d.quarter) AS n,
             (SELECT array_agg(DISTINCT u) FROM disc d2, unnest(d2.srcs) u
               WHERE d2.issuer_id = fy.issuer_id AND d2.scope = fy.scope AND d2.fiscal_year = fy.fiscal_year
                 AND d2.line_item_id = fy.line_item_id AND d2.quarter BETWEEN 1 AND 3) AS srcs
      FROM disc d WHERE d.issuer_id = fy.issuer_id AND d.scope = fy.scope AND d.fiscal_year = fy.fiscal_year
                    AND d.line_item_id = fy.line_item_id AND d.quarter BETWEEN 1 AND 3) x
    WHERE x.n = 3
      AND NOT EXISTS (SELECT 1 FROM disc d WHERE d.issuer_id = fy.issuer_id AND d.scope = fy.scope
                        AND d.fiscal_year = fy.fiscal_year AND d.line_item_id = fy.line_item_id AND d.quarter = 4)),
  r AS (
    SELECT issuer_id, scope, fiscal_year, quarter, line_item_id, code, measure, value, false AS derived, available_from, srcs FROM disc
    UNION ALL
    SELECT issuer_id, scope, fiscal_year, quarter, line_item_id, code, measure, value, true, available_from, srcs FROM q4)
  SELECT r.issuer_id, r.scope, r.fiscal_year, r.quarter, r.fiscal_year * 4 + r.quarter - 1, r.line_item_id, r.code, r.measure,
         r.value, r.derived, r.available_from, ARRAY(SELECT DISTINCT u FROM unnest(r.srcs) u ORDER BY 1)
  FROM r
$$;

-- Fundamentals at p_date (latest published quarter): TTM for flow items, period-end and 4-quarter average for
-- balances. value_sources: for each line item used, the sources of the quarters it was computed from.
CREATE OR REPLACE FUNCTION mart.fundamentals_asof(p_date date)
RETURNS TABLE (issuer_id bigint, scope text, fiscal_year smallint, quarter int, revenue_ttm numeric, npat_ttm numeric,
               npat_parent_ttm numeric, total_assets numeric, equity_total numeric, equity_parent numeric,
               equity_parent_avg numeric, roe_ttm numeric, value_sources jsonb)
LANGUAGE sql STABLE AS $$
  WITH qv AS (SELECT * FROM mart.quarter_values_asof(p_date)),
  w AS (
    SELECT issuer_id, scope, fiscal_year, quarter, qidx,
      max(value) FILTER (WHERE code = 'IS.REVENUE') AS rev, max(value) FILTER (WHERE code = 'IS.NPAT') AS npat,
      max(value) FILTER (WHERE code = 'IS.NPAT_PARENT') AS npat_parent, max(value) FILTER (WHERE code = 'BS.TOTAL_ASSETS') AS ta,
      max(value) FILTER (WHERE code = 'BS.EQUITY_TOTAL') AS eq,
      -- consolidated: no BS.NCI from any source leaves parent equity unknown; separate statements have none
      CASE WHEN scope = 'consolidated' THEN max(value) FILTER (WHERE code = 'BS.NCI')
           ELSE COALESCE(max(value) FILTER (WHERE code = 'BS.NCI'), 0) END AS nci
    FROM qv GROUP BY issuer_id, scope, fiscal_year, quarter, qidx),
  t AS (
    SELECT w.*, eq - nci AS eq_parent,
      CASE WHEN count(rev) OVER r4 = 4 THEN sum(rev) OVER r4 END AS rev_ttm,
      CASE WHEN count(npat) OVER r4 = 4 THEN sum(npat) OVER r4 END AS npat_ttm,
      CASE WHEN count(npat_parent) OVER r4 = 4 THEN sum(npat_parent) OVER r4 END AS npat_parent_ttm,
      max(eq - nci) OVER y4 AS eq_parent_4q_ago
    FROM w
    WINDOW r4 AS (PARTITION BY issuer_id, scope ORDER BY qidx RANGE BETWEEN 3 PRECEDING AND CURRENT ROW),
           y4 AS (PARTITION BY issuer_id, scope ORDER BY qidx RANGE BETWEEN 4 PRECEDING AND 4 PRECEDING)),
  f AS (
    SELECT DISTINCT ON (issuer_id, scope) * FROM t WHERE npat_parent_ttm IS NOT NULL ORDER BY issuer_id, scope, qidx DESC)
  SELECT f.issuer_id, f.scope, f.fiscal_year::smallint, f.quarter, f.rev_ttm, f.npat_ttm, f.npat_parent_ttm,
         f.ta, f.eq, f.eq_parent, (f.eq_parent + f.eq_parent_4q_ago) / 2,
         f.npat_parent_ttm / NULLIF((f.eq_parent + f.eq_parent_4q_ago) / 2, 0),
         (SELECT jsonb_object_agg(z.code, z.srcs) FROM (
            SELECT x.code, to_jsonb(array_agg(DISTINCT u ORDER BY u)) AS srcs
            FROM qv x CROSS JOIN LATERAL unnest(x.sources) u
            WHERE x.issuer_id = f.issuer_id AND x.scope = f.scope
              AND x.code IN ('IS.REVENUE','IS.NPAT','IS.NPAT_PARENT','BS.TOTAL_ASSETS','BS.EQUITY_TOTAL','BS.NCI')
              AND CASE WHEN x.measure = 'flow' THEN x.qidx BETWEEN f.qidx - 3 AND f.qidx ELSE x.qidx IN (f.qidx, f.qidx - 4) END
            GROUP BY x.code) z)
  FROM f
$$;

CREATE OR REPLACE FUNCTION mart.valuation_on(p_date date)
RETURNS TABLE (instrument_id bigint, ticker text, exchange_code text, issuer_id bigint, as_of date, price_date date,
               price numeric, shares bigint, market_cap numeric, fundamentals_period text, pe numeric, pb numeric,
               ps numeric, roe_ttm numeric, dividend_yield numeric,
               price_source text, shares_source text, dividend_sources text[], value_sources jsonb)
LANGUAGE sql STABLE AS $$
  SELECT l.instrument_id, l.ticker, l.exchange_code, l.issuer_id, p_date, px.trade_date, px.close, sh.n, px.close * sh.n,
         f.fiscal_year || 'Q' || f.quarter,
         px.close * sh.n / NULLIF(f.npat_parent_ttm, 0), px.close * sh.n / NULLIF(f.equity_parent, 0),
         px.close * sh.n / NULLIF(f.revenue_ttm, 0), f.roe_ttm, dv.cash / px.close,
         px.source_id, sh.source_id, dv.sources, f.value_sources
  FROM mart.listing_on(p_date) l
  JOIN LATERAL (SELECT trade_date, close, source_id FROM mart.price_eod_best b WHERE b.instrument_id = l.instrument_id AND b.trade_date <= p_date
                ORDER BY trade_date DESC LIMIT 1) px ON true
  LEFT JOIN LATERAL (SELECT so.outstanding_shares AS n, so.source_id FROM mkt.shares_outstanding so JOIN gov.source s USING (source_id)
                     WHERE so.instrument_id = l.instrument_id AND so.effective_date <= p_date AND so.outstanding_shares IS NOT NULL
                     ORDER BY so.effective_date DESC, s.analysis_priority LIMIT 1) sh ON true
  LEFT JOIN LATERAL (SELECT * FROM mart.fundamentals_asof(p_date) fa WHERE fa.issuer_id = l.issuer_id
                     ORDER BY (fa.scope = 'consolidated') DESC LIMIT 1) f ON true
  LEFT JOIN LATERAL (SELECT sum(c.cash_per_share) AS cash, array_agg(DISTINCT c.source_id) AS sources FROM (
                       SELECT DISTINCT ON (ca.ex_date) ca.cash_per_share, ca.source_id FROM mkt.corporate_action ca JOIN gov.source s USING (source_id)
                       WHERE ca.instrument_id = l.instrument_id AND ca.action_type = 'cash_dividend' AND ca.status <> 'cancelled'
                         AND ca.ex_date > p_date - 365 AND ca.ex_date <= p_date
                       ORDER BY ca.ex_date, s.analysis_priority) c) dv ON true
  WHERE l.instrument_type = 'equity'
$$;

CREATE OR REPLACE PROCEDURE mart.refresh_valuation(p_from date, p_to date) LANGUAGE plpgsql AS $$
DECLARE d date;
BEGIN
  DELETE FROM mart.valuation_daily WHERE as_of BETWEEN p_from AND p_to;
  FOR d IN SELECT DISTINCT trade_date FROM mkt.price_eod WHERE trade_date BETWEEN p_from AND p_to ORDER BY 1 LOOP
    INSERT INTO mart.valuation_daily (instrument_id, as_of, ticker, price, market_cap, pe, pb, ps, roe_ttm, dividend_yield,
                                      fundamentals_period, price_source, shares_source, dividend_sources, value_sources)
    SELECT instrument_id, as_of, ticker, price, market_cap, pe, pb, ps, roe_ttm, dividend_yield, fundamentals_period,
           price_source, shares_source, dividend_sources, value_sources
    FROM mart.valuation_on(d);
  END LOOP;
END $$;

GRANT SELECT ON mart.widata_original, mart.statement_availability TO app_reader;
GRANT EXECUTE ON FUNCTION mart.statement_value_asof(date), mart.statement_asof(date), mart.quarter_values_asof(date),
  mart.fundamentals_asof(date), mart.valuation_on(date) TO app_reader;
GRANT EXECUTE ON FUNCTION stg.statement_header_fields(), stg.core_only_payload_keys(), stg.statement_candidates(jsonb), stg.next_statement_version(jsonb, text),
  stg.insert_statement(jsonb, text, bigint, bigint) TO app_loader;
REVOKE EXECUTE ON FUNCTION stg.insert_resolved_statement(jsonb, text, bigint, bigint) FROM PUBLIC, app_reader, app_loader;
GRANT EXECUTE ON FUNCTION stg.insert_resolved_statement(jsonb, text, bigint, bigint) TO app_owner;

-- ---------- 4. Data catalogue in English (FDB-ADR-16) ----------
COMMENT ON SCHEMA gov  IS 'Data governance: sources, load batches, raw zone, identifier mapping, conflicts, quality, change log';
COMMENT ON SCHEMA stg  IS 'Staging zone and quarantine';
COMMENT ON SCHEMA ref  IS 'Reference data, identification, instruments and their terms';
COMMENT ON SCHEMA fin  IS 'Financial statements and external analysis';
COMMENT ON SCHEMA mkt  IS 'Market data and corporate events';
COMMENT ON SCHEMA fund IS 'Funds: NAV and holdings';
COMMENT ON SCHEMA pf   IS 'Personal portfolio';
COMMENT ON SCHEMA macro IS 'Macro, commodities, yields';
COMMENT ON SCHEMA mart IS 'Analytics layer: derived from the core, can be rebuilt';
COMMENT ON TABLE ref.listing IS 'Listings over time: a ticker change or exchange move creates a new row; the instrument stays the same';
COMMENT ON TABLE fin.statement_value IS 'Line-item values as published (XBRL-style facts)';
COMMENT ON TABLE fin.statement_note_item IS 'Company-specific notes, not standardised, for lookup only';
COMMENT ON TABLE mkt.price_eod IS 'Unadjusted end-of-day prices, stored side by side per source';
COMMENT ON TABLE stg.staging_record IS 'Standardised records awaiting reconciliation (pending) or in quarantine (quarantined)';
COMMENT ON TABLE gov.source_conflict IS 'Source differences beyond the threshold and how they were resolved';
COMMENT ON COLUMN fin.financial_statement.published_date IS 'Date the company disclosed the statement, as given by the source; NULL when the source does not give it. The date the market knew is mart.statement_availability.available_from (FDB-ADR-44): this date; else, for a source''s first version of the period, the published date of WiData''s original version, else the regulatory disclosure deadline; for a later version, or a resolved record holding values of one, the date findb received it (known_at, in Vietnam time)';
COMMENT ON COLUMN fin.financial_statement.audit_status IS 'Audit status as given by the source; unknown when no source gives it, in which case the latest applicable disclosure deadline is used';
COMMENT ON COLUMN fin.financial_statement.field_source IS 'Source of each header field (published_date, audit_status, period_basis, template, period_start, period_end); in a resolved record fields can come from different sources';
COMMENT ON COLUMN mart.valuation_daily.price_source IS 'Source of the price used';
COMMENT ON COLUMN mart.valuation_daily.shares_source IS 'Source of the share count used';
COMMENT ON COLUMN mart.valuation_daily.dividend_sources IS 'Sources of the cash dividends in the dividend yield';
COMMENT ON COLUMN mart.valuation_daily.value_sources IS 'For each statement line item used, the sources of the quarters it was computed from';
COMMENT ON COLUMN fin.financial_statement.from_restatement IS 'True for a resolved record holding values of a restated version (its source already had an earlier version of the period); it is dated by known_at (FDB-ADR-44)';
COMMENT ON COLUMN fin.statement_value.source_id IS 'Source of this value; in a resolved record (source manual) each value keeps the source it came from, or manual when entered by hand';
COMMENT ON COLUMN fin.financial_statement.known_at IS 'Time the system received the figures';

-- ---------- 5. Rebuild stored derived data under the new rules ----------
REFRESH MATERIALIZED VIEW mart.price_adjusted;
DO $$ DECLARE d_from date; d_to date; BEGIN
  SELECT min(as_of), max(as_of) INTO d_from, d_to FROM mart.valuation_daily;
  IF d_from IS NOT NULL THEN CALL mart.refresh_valuation(d_from, d_to); END IF;
END $$;

COMMIT;
