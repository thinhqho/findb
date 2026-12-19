-- =====================================================================
-- Align an existing database with FDB-ADR-9 and FDB-ADR-42 (FDB-TASK-2); English catalogue (FDB-ADR-16)
--   1. Source priority manual 0, finlens 1, widata 2 (gov.source, valuation-core data contract).
--   2. Per-value provenance: fin.statement_value.source_id, fin.financial_statement.field_source,
--      audit status 'unknown'; existing rows are backfilled with their statement's source.
--   3. Per-value statement resolution (stg) and analysis (mart) functions, as in sql/06 and sql/07.
--   4. English catalogue comments, as in sql/08.
--   5. Rebuild of stored derived data: mart.price_adjusted and mart.valuation_daily over its stored range.
-- A new database gets all of this from sql/0*.sql. Re-runnable: a second run changes no stored source data.
-- Applying it to the RDS database requires Thinh's approval.
-- =====================================================================
BEGIN;
SET LOCAL app.actor = 'migration:2026-12-19_finlens_first_priority';
SET LOCAL app.reason = 'FDB-TASK-2: FDB-ADR-9 source priority, FDB-ADR-42 per-value provenance';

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
UPDATE fin.financial_statement s
SET field_source = (SELECT COALESCE(jsonb_object_agg(f, s.source_id), '{}') FROM unnest(ARRAY['period_start','period_end','period_basis','template','audit_status','published_date']) f
                    WHERE to_jsonb(s)->>f IS NOT NULL AND NOT (f = 'audit_status' AND s.audit_status = 'unknown'))
WHERE s.field_source = '{}';

ALTER TABLE fin.statement_value ADD COLUMN IF NOT EXISTS source_id text REFERENCES gov.source;
UPDATE fin.statement_value v SET source_id = s.source_id
FROM fin.financial_statement s WHERE s.statement_id = v.statement_id AND v.source_id IS NULL;
ALTER TABLE fin.statement_value ALTER COLUMN source_id SET NOT NULL;

-- ---------- 3. Statement resolution and analysis functions ----------
CREATE OR REPLACE FUNCTION stg.statement_header_fields() RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT ARRAY['period_start','period_end','period_basis','template','audit_status','published_date']
$$;

CREATE OR REPLACE FUNCTION stg.insert_statement(p_payload jsonb, p_source text, p_batch bigint, p_raw bigint) RETURNS bigint
LANGUAGE plpgsql AS $$
-- Optional payload keys for a resolved record (FDB-ADR-42): field_sources {"<header field>": source},
-- value_sources {"<line_item_id>": source}. Missing entries take p_source.
DECLARE v_id bigint; v_ver smallint;
BEGIN
  SELECT COALESCE(max(version_no), 0) + 1 INTO v_ver FROM fin.financial_statement
   WHERE issuer_id = (p_payload->>'issuer_id')::bigint AND fiscal_year = (p_payload->>'fiscal_year')::smallint
     AND fiscal_period = p_payload->>'fiscal_period' AND scope = p_payload->>'scope' AND source_id = p_source;
  -- phiên bản cũ của cùng nguồn: đánh dấu đã bị thay (không xoá)
  UPDATE fin.financial_statement SET superseded_at = now()
   WHERE issuer_id = (p_payload->>'issuer_id')::bigint AND fiscal_year = (p_payload->>'fiscal_year')::smallint
     AND fiscal_period = p_payload->>'fiscal_period' AND scope = p_payload->>'scope' AND source_id = p_source
     AND superseded_at IS NULL;
  INSERT INTO fin.financial_statement (issuer_id, fiscal_year, fiscal_period, period_start, period_end, scope, period_basis,
         audit_status, template, source_id, version_no, published_date, batch_id, raw_id, field_source)
  VALUES ((p_payload->>'issuer_id')::bigint, (p_payload->>'fiscal_year')::smallint, p_payload->>'fiscal_period',
          (p_payload->>'period_start')::date, (p_payload->>'period_end')::date, p_payload->>'scope', p_payload->>'period_basis',
          COALESCE(NULLIF(p_payload->>'audit_status', 'unknown'), 'unknown'), p_payload->>'template', p_source, v_ver,
          (p_payload->>'published_date')::date, p_batch, p_raw,
          (SELECT COALESCE(jsonb_object_agg(f, COALESCE(p_payload->'field_sources'->>f, p_source)), '{}')
             FROM unnest(stg.statement_header_fields()) f
            WHERE p_payload->>f IS NOT NULL AND NOT (f = 'audit_status' AND p_payload->>f = 'unknown')))
  RETURNING statement_id INTO v_id;
  INSERT INTO fin.statement_value (statement_id, line_item_id, value, source_id)
  SELECT v_id, key::int, value::numeric, COALESCE(p_payload->'value_sources'->>key, p_source) FROM jsonb_each_text(p_payload->'values');
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION stg.statement_payload(p_statement_id bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('issuer_id', s.issuer_id, 'fiscal_year', s.fiscal_year, 'fiscal_period', s.fiscal_period,
           'scope', s.scope, 'period_start', s.period_start, 'period_end', s.period_end, 'period_basis', s.period_basis,
           'template', s.template, 'audit_status', NULLIF(s.audit_status, 'unknown'), 'published_date', s.published_date,
           'field_sources', s.field_source,
           'values', (SELECT jsonb_object_agg(v.line_item_id::text, v.value) FROM fin.statement_value v WHERE v.statement_id = s.statement_id),
           'value_sources', (SELECT jsonb_object_agg(v.line_item_id::text, v.source_id) FROM fin.statement_value v WHERE v.statement_id = s.statement_id))
  FROM fin.financial_statement s WHERE s.statement_id = p_statement_id
$$;

CREATE OR REPLACE FUNCTION stg.statement_candidates(p_key jsonb)
RETURNS TABLE (staging_id bigint, source_id text, pr smallint, payload jsonb) LANGUAGE sql STABLE AS $$
  SELECT DISTINCT ON (s.source_id) s.staging_id, s.source_id, g.analysis_priority, s.payload
  FROM stg.staging_record s JOIN gov.source g USING (source_id)
  WHERE s.dataset = 'financial_statement' AND s.record_key = p_key AND s.status = 'quarantined'
  ORDER BY s.source_id, s.staging_id DESC
$$;

CREATE OR REPLACE FUNCTION stg.finalize_statement(p_key jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE final jsonb := p_key; fsrc jsonb := '{}'; vals jsonb := '{}'; vsrc jsonb := '{}'; f text; v text; src text;
        k record; one_src text; n_src int; base stg.staging_record;
BEGIN
  FOREACH f IN ARRAY stg.statement_header_fields() LOOP
    SELECT c.payload->>f, COALESCE(c.payload->'field_sources'->>f, c.source_id) INTO v, src
    FROM stg.statement_candidates(p_key) c
    WHERE c.payload->>f IS NOT NULL AND NOT (f = 'audit_status' AND c.payload->>f = 'unknown')
    ORDER BY c.pr LIMIT 1;
    IF v IS NOT NULL THEN
      final := final || jsonb_build_object(f, v);
      fsrc := fsrc || jsonb_build_object(f, src);
    END IF;
  END LOOP;

  SELECT COALESCE(jsonb_object_agg(x.li, x.val), '{}'), COALESCE(jsonb_object_agg(x.li, x.src), '{}') INTO vals, vsrc
  FROM (SELECT DISTINCT ON (e.key) e.key AS li, e.value AS val, COALESCE(c.payload->'value_sources'->>e.key, c.source_id) AS src
        FROM stg.statement_candidates(p_key) c CROSS JOIN LATERAL jsonb_each(c.payload->'values') e
        JOIN fin.line_item li ON li.line_item_id = e.key::int
        WHERE li.measure = 'stock' OR c.payload->>'period_basis' = final->>'period_basis'
        ORDER BY e.key, c.pr) x;

  FOR k IN SELECT field, resolution, chosen_source, resolved_value, values_by_source FROM gov.source_conflict
           WHERE dataset = 'financial_statement' AND record_key = p_key AND status = 'resolved' AND NOT finalized LOOP
    vals := vals || jsonb_build_object(split_part(k.field, ':', 2),
            CASE WHEN k.resolution = 'manual_value' THEN to_jsonb(k.resolved_value) ELSE k.values_by_source->k.chosen_source END);
    vsrc := vsrc || jsonb_build_object(split_part(k.field, ':', 2),
            CASE WHEN k.resolution = 'manual_value' THEN 'manual' ELSE k.chosen_source END);
  END LOOP;

  SELECT count(DISTINCT x), max(x) INTO n_src, one_src
  FROM (SELECT value AS x FROM jsonb_each_text(vsrc) UNION ALL SELECT value FROM jsonb_each_text(fsrc)) u;
  final := final || jsonb_build_object('values', vals, 'value_sources', vsrc, 'field_sources', fsrc);

  IF n_src = 1 AND one_src <> 'manual' THEN
    SELECT s.* INTO base FROM stg.staging_record s JOIN stg.statement_candidates(p_key) c USING (staging_id) WHERE c.source_id = one_src;
    PERFORM stg.insert_statement(final, one_src, base.batch_id, base.raw_id);
  ELSE
    PERFORM stg.insert_statement(final, 'manual', NULL, NULL);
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

CREATE OR REPLACE VIEW mart.statement_availability AS
WITH h AS (
  SELECT s.*,
         COALESCE(s.published_date, pd.published_date) AS published_date_used,
         CASE WHEN s.published_date IS NOT NULL THEN COALESCE(s.field_source->>'published_date', s.source_id)
              ELSE pd.src END AS published_date_source,
         CASE WHEN s.audit_status <> 'unknown' THEN s.audit_status ELSE COALESCE(au.audit_status, 'unknown') END AS audit_status_used,
         CASE WHEN s.audit_status <> 'unknown' THEN COALESCE(s.field_source->>'audit_status', s.source_id)
              ELSE au.src END AS audit_status_source
  FROM fin.financial_statement s
  LEFT JOIN LATERAL (
    SELECT o.published_date, COALESCE(o.field_source->>'published_date', o.source_id) AS src
    FROM fin.financial_statement o JOIN gov.source g ON g.source_id = o.source_id
    WHERE o.issuer_id = s.issuer_id AND o.fiscal_year = s.fiscal_year AND o.fiscal_period = s.fiscal_period
      AND o.scope = s.scope AND o.source_id <> s.source_id AND o.superseded_at IS NULL AND o.published_date IS NOT NULL
    ORDER BY g.analysis_priority LIMIT 1) pd ON s.published_date IS NULL
  LEFT JOIN LATERAL (
    SELECT o.audit_status, COALESCE(o.field_source->>'audit_status', o.source_id) AS src
    FROM fin.financial_statement o JOIN gov.source g ON g.source_id = o.source_id
    WHERE o.issuer_id = s.issuer_id AND o.fiscal_year = s.fiscal_year AND o.fiscal_period = s.fiscal_period
      AND o.scope = s.scope AND o.source_id <> s.source_id AND o.superseded_at IS NULL AND o.audit_status <> 'unknown'
    ORDER BY g.analysis_priority LIMIT 1) au ON s.audit_status = 'unknown'
)
SELECT h.*,
       COALESCE(h.published_date_used, h.period_end + (
         SELECT d.days_after_period_end FROM fin.disclosure_deadline d
         WHERE d.period_kind = CASE WHEN h.fiscal_period LIKE 'Q%' THEN 'quarter' WHEN h.fiscal_period LIKE 'H%' THEN 'half_year' ELSE 'year' END
           AND d.scope = h.scope AND d.valid_from <= h.period_end AND (d.valid_to IS NULL OR d.valid_to > h.period_end)
           AND (NOT d.reviewed OR h.audit_status_used IN ('reviewed','unknown'))
         ORDER BY d.valid_from DESC, d.days_after_period_end DESC LIMIT 1)) AS available_from
FROM h;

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
      max(value) FILTER (WHERE code = 'BS.EQUITY_TOTAL') AS eq, COALESCE(max(value) FILTER (WHERE code = 'BS.NCI'), 0) AS nci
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
               ps numeric, roe_ttm numeric, dividend_yield numeric, price_source text, value_sources jsonb)
LANGUAGE sql STABLE AS $$
  SELECT l.instrument_id, l.ticker, l.exchange_code, l.issuer_id, p_date, px.trade_date, px.close, sh.n, px.close * sh.n,
         f.fiscal_year || 'Q' || f.quarter,
         px.close * sh.n / NULLIF(f.npat_parent_ttm, 0), px.close * sh.n / NULLIF(f.equity_parent, 0),
         px.close * sh.n / NULLIF(f.revenue_ttm, 0), f.roe_ttm, dv.cash / px.close, px.source_id, f.value_sources
  FROM mart.listing_on(p_date) l
  JOIN LATERAL (SELECT trade_date, close, source_id FROM mart.price_eod_best b WHERE b.instrument_id = l.instrument_id AND b.trade_date <= p_date
                ORDER BY trade_date DESC LIMIT 1) px ON true
  CROSS JOIN LATERAL (SELECT mart.shares_on(l.instrument_id, p_date) AS n) sh
  LEFT JOIN LATERAL (SELECT * FROM mart.fundamentals_asof(p_date) fa WHERE fa.issuer_id = l.issuer_id
                     ORDER BY (fa.scope = 'consolidated') DESC LIMIT 1) f ON true
  LEFT JOIN LATERAL (SELECT sum(c.cash_per_share) AS cash FROM (
                       SELECT DISTINCT ON (ca.ex_date) ca.cash_per_share FROM mkt.corporate_action ca JOIN gov.source s USING (source_id)
                       WHERE ca.instrument_id = l.instrument_id AND ca.action_type = 'cash_dividend' AND ca.status <> 'cancelled'
                         AND ca.ex_date > p_date - 365 AND ca.ex_date <= p_date
                       ORDER BY ca.ex_date, s.analysis_priority) c) dv ON true
  WHERE l.instrument_type = 'equity'
$$;

GRANT SELECT ON mart.statement_availability TO app_reader;
GRANT EXECUTE ON FUNCTION mart.statement_value_asof(date), mart.statement_asof(date), mart.quarter_values_asof(date),
  mart.fundamentals_asof(date), mart.valuation_on(date) TO app_reader;
GRANT EXECUTE ON FUNCTION stg.statement_header_fields(), stg.statement_candidates(jsonb) TO app_loader;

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
COMMENT ON COLUMN fin.financial_statement.published_date IS 'Date the company disclosed the statement, as given by the source; NULL when the source does not give it. The date the market knew is mart.statement_availability.available_from: this date, else another source''s date for the same period, else the regulatory disclosure deadline';
COMMENT ON COLUMN fin.financial_statement.audit_status IS 'Audit status as given by the source; unknown when no source gives it, in which case the latest applicable disclosure deadline is used';
COMMENT ON COLUMN fin.financial_statement.field_source IS 'Source of each header field (published_date, audit_status, period_basis, template, period_start, period_end); in a resolved record fields can come from different sources';
COMMENT ON COLUMN fin.statement_value.source_id IS 'Source of this value; in a resolved record (source manual) each value keeps the source it came from, or manual when entered by hand';
COMMENT ON COLUMN fin.financial_statement.known_at IS 'Time the system received the figures';

-- ---------- 5. Rebuild stored derived data under the new rules ----------
REFRESH MATERIALIZED VIEW mart.price_adjusted;
DO $$ DECLARE d_from date; d_to date; BEGIN
  SELECT min(as_of), max(as_of) INTO d_from, d_to FROM mart.valuation_daily;
  IF d_from IS NOT NULL THEN CALL mart.refresh_valuation(d_from, d_to); END IF;
END $$;

COMMIT;
