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

-- ---------- BCTC đúng thời điểm ----------
-- Ngày thị trường biết = ngày công bố; thiếu thì cuối kỳ + hạn công bố theo quy định
CREATE OR REPLACE VIEW mart.statement_availability AS
SELECT s.*,
       COALESCE(s.published_date, s.period_end + (
         SELECT d.days_after_period_end FROM fin.disclosure_deadline d
         WHERE d.period_kind = CASE WHEN s.fiscal_period LIKE 'Q%' THEN 'quarter' WHEN s.fiscal_period LIKE 'H%' THEN 'half_year' ELSE 'year' END
           AND d.scope = s.scope AND d.valid_from <= s.period_end AND (d.valid_to IS NULL OR d.valid_to > s.period_end)
           AND (NOT d.reviewed OR s.audit_status = 'reviewed')
         ORDER BY d.valid_from DESC, d.reviewed DESC LIMIT 1)) AS available_from
FROM fin.financial_statement s;

-- Mỗi (tổ chức, năm, kỳ, phạm vi): phiên bản mới nhất đã được biết tại ngày p_date, nguồn ưu tiên nhất
CREATE OR REPLACE FUNCTION mart.statement_asof(p_date date)
RETURNS TABLE (statement_id bigint, issuer_id bigint, fiscal_year smallint, fiscal_period text, scope text,
               period_basis text, period_end date, available_from date, source_id text)
LANGUAGE sql STABLE AS $$
  SELECT DISTINCT ON (a.issuer_id, a.fiscal_year, a.fiscal_period, a.scope)
         a.statement_id, a.issuer_id, a.fiscal_year, a.fiscal_period, a.scope, a.period_basis, a.period_end, a.available_from, a.source_id
  FROM mart.statement_availability a JOIN gov.source s USING (source_id)
  WHERE a.available_from <= p_date
  ORDER BY a.issuer_id, a.fiscal_year, a.fiscal_period, a.scope, s.analysis_priority, a.version_no DESC
$$;

-- Giá trị theo quý rời rạc tại ngày p_date: luỹ kế -> quý; thiếu Q4 thì suy từ cả năm (cột derived)
CREATE OR REPLACE FUNCTION mart.quarter_values_asof(p_date date)
RETURNS TABLE (issuer_id bigint, scope text, fiscal_year smallint, quarter int, qidx int, line_item_id integer,
               code text, measure text, value numeric, derived boolean, available_from date)
LANGUAGE sql STABLE AS $$
  WITH s AS (SELECT * FROM mart.statement_asof(p_date)),
  q AS (
    SELECT s.issuer_id, s.scope, s.fiscal_year, substr(s.fiscal_period, 2)::int AS quarter, s.period_basis, s.available_from,
           v.line_item_id, li.code, li.measure, v.value
    FROM s JOIN fin.statement_value v USING (statement_id) JOIN fin.line_item li USING (line_item_id)
    WHERE s.fiscal_period IN ('Q1','Q2','Q3','Q4')),
  disc AS (
    SELECT issuer_id, scope, fiscal_year, quarter, line_item_id, code, measure, available_from,
           CASE WHEN measure = 'flow' AND period_basis = 'ytd'
                THEN value - COALESCE(lag(value) OVER (PARTITION BY issuer_id, scope, fiscal_year, line_item_id ORDER BY quarter), 0)
                ELSE value END AS value
    FROM q),
  fy AS (
    SELECT s.issuer_id, s.scope, s.fiscal_year, s.available_from, v.line_item_id, li.code, li.measure, v.value
    FROM s JOIN fin.statement_value v USING (statement_id) JOIN fin.line_item li USING (line_item_id)
    WHERE s.fiscal_period = 'FY'),
  q4 AS (
    SELECT fy.issuer_id, fy.scope, fy.fiscal_year, 4 AS quarter, fy.line_item_id, fy.code, fy.measure, fy.available_from,
           CASE WHEN fy.measure = 'flow' THEN fy.value - sum(d.value) ELSE fy.value END AS value
    FROM fy JOIN disc d ON d.issuer_id = fy.issuer_id AND d.scope = fy.scope AND d.fiscal_year = fy.fiscal_year
                       AND d.line_item_id = fy.line_item_id AND d.quarter BETWEEN 1 AND 3
    WHERE NOT EXISTS (SELECT 1 FROM disc x WHERE x.issuer_id = fy.issuer_id AND x.scope = fy.scope
                        AND x.fiscal_year = fy.fiscal_year AND x.line_item_id = fy.line_item_id AND x.quarter = 4)
    GROUP BY fy.issuer_id, fy.scope, fy.fiscal_year, fy.line_item_id, fy.code, fy.measure, fy.available_from, fy.value
    HAVING count(DISTINCT d.quarter) = 3)
  SELECT issuer_id, scope, fiscal_year, quarter, fiscal_year * 4 + quarter - 1, line_item_id, code, measure, value, false, available_from FROM disc
  UNION ALL
  SELECT issuer_id, scope, fiscal_year, quarter, fiscal_year * 4 + quarter - 1, line_item_id, code, measure, value, true, available_from FROM q4
$$;

-- Cơ bản tại ngày p_date (quý gần nhất đã công bố): TTM cho chỉ tiêu phát sinh, số cuối kỳ và bình quân 4 quý cho số dư
CREATE OR REPLACE FUNCTION mart.fundamentals_asof(p_date date)
RETURNS TABLE (issuer_id bigint, scope text, fiscal_year smallint, quarter int, revenue_ttm numeric, npat_ttm numeric,
               npat_parent_ttm numeric, total_assets numeric, equity_total numeric, equity_parent numeric,
               equity_parent_avg numeric, roe_ttm numeric)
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
           y4 AS (PARTITION BY issuer_id, scope ORDER BY qidx RANGE BETWEEN 4 PRECEDING AND 4 PRECEDING))
  SELECT DISTINCT ON (issuer_id, scope) issuer_id, scope, fiscal_year::smallint, quarter, rev_ttm, npat_ttm, npat_parent_ttm,
         ta, eq, eq_parent, (eq_parent + eq_parent_4q_ago) / 2,
         npat_parent_ttm / NULLIF((eq_parent + eq_parent_4q_ago) / 2, 0)
  FROM t WHERE npat_parent_ttm IS NOT NULL
  ORDER BY issuer_id, scope, qidx DESC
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
               ps numeric, roe_ttm numeric, dividend_yield numeric)
LANGUAGE sql STABLE AS $$
  SELECT l.instrument_id, l.ticker, l.exchange_code, l.issuer_id, p_date, px.trade_date, px.close, sh.n, px.close * sh.n,
         f.fiscal_year || 'Q' || f.quarter,
         px.close * sh.n / NULLIF(f.npat_parent_ttm, 0), px.close * sh.n / NULLIF(f.equity_parent, 0),
         px.close * sh.n / NULLIF(f.revenue_ttm, 0), f.roe_ttm, dv.cash / px.close
  FROM mart.listing_on(p_date) l
  JOIN LATERAL (SELECT trade_date, close FROM mart.price_eod_best b WHERE b.instrument_id = l.instrument_id AND b.trade_date <= p_date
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

-- Định giá theo ngày, lưu sẵn cho truy vấn chuỗi thời gian và panel; nạp thêm theo khoảng ngày
CREATE TABLE mart.valuation_daily (
  instrument_id bigint NOT NULL, as_of date NOT NULL, ticker text, price numeric, market_cap numeric,
  pe numeric, pb numeric, ps numeric, roe_ttm numeric, dividend_yield numeric, fundamentals_period text,
  PRIMARY KEY (instrument_id, as_of)
);
CREATE INDEX valuation_daily_date_idx ON mart.valuation_daily (as_of);

CREATE OR REPLACE PROCEDURE mart.refresh_valuation(p_from date, p_to date) LANGUAGE plpgsql AS $$
DECLARE d date;
BEGIN
  DELETE FROM mart.valuation_daily WHERE as_of BETWEEN p_from AND p_to;
  FOR d IN SELECT DISTINCT trade_date FROM mkt.price_eod WHERE trade_date BETWEEN p_from AND p_to ORDER BY 1 LOOP
    INSERT INTO mart.valuation_daily
    SELECT instrument_id, as_of, ticker, price, market_cap, pe, pb, ps, roe_ttm, dividend_yield, fundamentals_period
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
