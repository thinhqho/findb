-- =====================================================================
-- 07 LỚP PHÂN TÍCH (mart): chỉ dẫn xuất từ lõi, dựng lại được bất kỳ lúc nào
-- =====================================================================

-- ---------- Tập công cụ tại một ngày (chống survivorship bias) ----------
CREATE OR REPLACE FUNCTION mart.listing_on(p_date date)
RETURNS TABLE (instrument_id bigint, listing_id bigint, ticker text, exchange_code text, instrument_type text,
               issuer_id bigint, industry_id integer)
LANGUAGE sql STABLE AS $$
  SELECT l.instrument_id, l.listing_id, l.ticker, l.exchange_code, i.instrument_type, i.issuer_id,
         (SELECT oi.industry_id FROM ref.organization_industry oi JOIN gov.source s USING (source_id)
           WHERE oi.organization_id = i.issuer_id AND oi.valid @> p_date ORDER BY s.analysis_priority LIMIT 1)
  FROM ref.listing l JOIN ref.instrument i USING (instrument_id)
  WHERE l.is_primary AND l.valid @> p_date
$$;

-- ---------- Values used for analysis: priority manual -> finlens -> widata (FDB-ADR-9) ----------
CREATE OR REPLACE VIEW mart.price_eod_best AS
SELECT DISTINCT ON (p.instrument_id, p.trade_date) p.*
FROM mkt.price_eod p JOIN gov.source s USING (source_id)
ORDER BY p.instrument_id, p.trade_date, s.analysis_priority;

CREATE OR REPLACE FUNCTION mart.shares_on(p_instrument bigint, p_date date) RETURNS bigint LANGUAGE sql STABLE AS $$
  SELECT so.outstanding_shares FROM mkt.shares_outstanding so JOIN gov.source s USING (source_id)
  WHERE so.instrument_id = p_instrument AND so.effective_date <= p_date AND so.outstanding_shares IS NOT NULL
  ORDER BY so.effective_date DESC, s.analysis_priority LIMIT 1
$$;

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

-- ---------- Giá điều chỉnh theo sự kiện doanh nghiệp ----------
-- Hệ số tại ngày GDKHQ (nhân vào giá TRƯỚC ngày đó):
--   cổ tức tiền (P-D)/P; cổ tức cổ phiếu, thưởng base/(base+new); tách, gộp base/new;
--   quyền mua (P*base + giá phát hành*new)/((base+new)*P)
CREATE OR REPLACE VIEW mart.adjustment_factor AS
SELECT ca.action_id, ca.instrument_id, ca.ex_date, ca.action_type,
       CASE ca.action_type
         WHEN 'cash_dividend'  THEN (prev.close - ca.cash_per_share) / prev.close
         WHEN 'rights_issue'   THEN (prev.close * ca.ratio_base + ca.issue_price * ca.ratio_new) / ((ca.ratio_base + ca.ratio_new) * prev.close)
         WHEN 'split'          THEN ca.ratio_base / ca.ratio_new
         WHEN 'reverse_split'  THEN ca.ratio_base / ca.ratio_new
         ELSE ca.ratio_base / (ca.ratio_base + ca.ratio_new)
       END AS factor
FROM (SELECT DISTINCT ON (c.instrument_id, c.action_type, c.ex_date) c.*
      FROM mkt.corporate_action c JOIN gov.source s USING (source_id)
      WHERE c.status <> 'cancelled' AND c.ex_date IS NOT NULL
        AND c.action_type IN ('cash_dividend','stock_dividend','bonus_share','split','reverse_split','rights_issue')
      ORDER BY c.instrument_id, c.action_type, c.ex_date, s.analysis_priority) ca
JOIN LATERAL (SELECT p.close FROM mart.price_eod_best p WHERE p.instrument_id = ca.instrument_id AND p.trade_date < ca.ex_date
              ORDER BY p.trade_date DESC LIMIT 1) prev ON true;

CREATE MATERIALIZED VIEW mart.price_adjusted AS
SELECT p.instrument_id, p.trade_date, p.close,
       p.close * COALESCE((SELECT exp(sum(ln(f.factor))) FROM mart.adjustment_factor f
                           WHERE f.instrument_id = p.instrument_id AND f.ex_date > p.trade_date AND f.factor > 0), 1) AS adj_close
FROM mart.price_eod_best p
WITH NO DATA;
CREATE UNIQUE INDEX price_adjusted_pk ON mart.price_adjusted (instrument_id, trade_date);

-- ---------- Định giá tại một ngày (chỉ dùng BCTC đã công bố trước ngày đó) ----------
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

-- Định giá theo ngày, lưu sẵn cho truy vấn chuỗi thời gian và panel; nạp thêm theo khoảng ngày
CREATE TABLE mart.valuation_daily (
  instrument_id bigint NOT NULL, as_of date NOT NULL, ticker text, price numeric, market_cap numeric,
  pe numeric, pb numeric, ps numeric, roe_ttm numeric, dividend_yield numeric, fundamentals_period text,
  price_source text, shares_source text, dividend_sources text[], value_sources jsonb,   -- provenance (FDB-ADR-42)
  PRIMARY KEY (instrument_id, as_of)
);
CREATE INDEX valuation_daily_date_idx ON mart.valuation_daily (as_of);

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

-- ---------- Danh mục cá nhân: giá vốn bình quân gia quyền ('avg') hoặc FIFO ('fifo') tại ngày p_date ----------
CREATE OR REPLACE FUNCTION mart.cost_basis(p_date date, p_method text)
RETURNS TABLE (account_id bigint, instrument_id bigint, quantity numeric, cost_total numeric, avg_cost numeric, realized_pnl numeric)
LANGUAGE plpgsql AS $$
DECLARE e record; k text; st jsonb := '{}'; cur jsonb; lots jsonb; lot jsonb; take numeric; rem numeric; cost_out numeric; i int;
BEGIN
  IF p_method NOT IN ('avg','fifo') THEN RAISE EXCEPTION 'p_method phải là avg hoặc fifo'; END IF;
  FOR e IN
    SELECT t.account_id, t.instrument_id, t.trade_date AS d, 1 AS ord, t.trade_id AS id,
           CASE WHEN t.side IN ('buy','open_long') THEN t.quantity ELSE -t.quantity END AS q,
           CASE WHEN t.side IN ('buy','open_long') THEN t.quantity * t.price + t.fee + t.tax
                ELSE t.quantity * t.price - t.fee - t.tax END AS amt
    FROM pf.trade t WHERE t.trade_date <= p_date AND t.side IN ('buy','sell','open_long','close_long')
    UNION ALL
    SELECT a.account_id, a.instrument_id, a.effective_date, 0, a.adjustment_id, a.quantity_change, a.cost_change
    FROM pf.position_adjustment a WHERE a.effective_date <= p_date
    ORDER BY d, ord, id
  LOOP
    k := e.account_id || ':' || e.instrument_id;
    cur := COALESCE(st->k, jsonb_build_object('q', 0, 'c', 0, 'r', 0, 'lots', '[]'::jsonb));
    IF e.q > 0 THEN   -- mua hoặc nhận thêm cổ phiếu: thêm một lô
      cur := jsonb_set(jsonb_set(cur, '{q}', to_jsonb((cur->>'q')::numeric + e.q)), '{c}', to_jsonb((cur->>'c')::numeric + e.amt));
      cur := jsonb_set(cur, '{lots}', (cur->'lots') || jsonb_build_array(jsonb_build_object('q', e.q, 'c', e.amt)));
    ELSE              -- bán: giảm vị thế theo phương pháp
      rem := -e.q;
      IF p_method = 'avg' THEN
        cost_out := (cur->>'c')::numeric * rem / NULLIF((cur->>'q')::numeric, 0);
      ELSE
        cost_out := 0; lots := '[]';
        FOR i IN 0 .. jsonb_array_length(cur->'lots') - 1 LOOP
          lot := cur->'lots'->i;
          IF rem > 0 THEN
            take := LEAST(rem, (lot->>'q')::numeric);
            cost_out := cost_out + (lot->>'c')::numeric * take / (lot->>'q')::numeric;
            rem := rem - take;
            IF (lot->>'q')::numeric > take THEN
              lots := lots || jsonb_build_array(jsonb_build_object('q', (lot->>'q')::numeric - take,
                                 'c', (lot->>'c')::numeric * ((lot->>'q')::numeric - take) / (lot->>'q')::numeric));
            END IF;
          ELSE
            lots := lots || jsonb_build_array(lot);
          END IF;
        END LOOP;
        cur := jsonb_set(cur, '{lots}', lots);
      END IF;
      cur := jsonb_set(cur, '{q}', to_jsonb((cur->>'q')::numeric + e.q));
      cur := jsonb_set(cur, '{c}', to_jsonb((cur->>'c')::numeric - cost_out));
      IF e.ord = 1 THEN   -- chỉ giao dịch bán tạo lãi lỗ đã thực hiện
        cur := jsonb_set(cur, '{r}', to_jsonb((cur->>'r')::numeric + e.amt - cost_out));
      END IF;
    END IF;
    st := jsonb_set(st, ARRAY[k], cur);
  END LOOP;
  RETURN QUERY
  SELECT split_part(key, ':', 1)::bigint, split_part(key, ':', 2)::bigint, (value->>'q')::numeric, (value->>'c')::numeric,
         (value->>'c')::numeric / NULLIF((value->>'q')::numeric, 0), (value->>'r')::numeric
  FROM jsonb_each(st);
END $$;

CREATE OR REPLACE FUNCTION mart.portfolio_position(p_date date, p_method text DEFAULT 'avg')
RETURNS TABLE (account_id bigint, instrument_id bigint, quantity numeric, avg_cost numeric, cost_total numeric,
               price numeric, market_value numeric, unrealized_pnl numeric, realized_pnl numeric)
LANGUAGE sql AS $$
  SELECT cb.account_id, cb.instrument_id, cb.quantity, cb.avg_cost, cb.cost_total, px.close, cb.quantity * px.close,
         cb.quantity * px.close - cb.cost_total, cb.realized_pnl
  FROM mart.cost_basis(p_date, p_method) cb
  LEFT JOIN LATERAL (SELECT close FROM mart.price_eod_best b WHERE b.instrument_id = cb.instrument_id AND b.trade_date <= p_date
                     ORDER BY trade_date DESC LIMIT 1) px ON true
$$;
