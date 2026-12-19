-- =====================================================================
-- 08 DỮ LIỆU THAM CHIẾU BAN ĐẦU, QUY TẮC CHẤT LƯỢNG, DATA CONTRACT
-- =====================================================================

-- Mã MIC theo ISO 10383 (đối chiếu 12/2026): HOSE = XSTC (operating MIC); HNX = HSTC (operating MIC);
-- UPCoM = XHNX và phái sinh HNX = XHNF (segment MIC thuộc HSTC). Hệ thống trái phiếu riêng lẻ của HNX không có MIC riêng.
INSERT INTO ref.exchange (exchange_code, name, country_code, mic) VALUES
  ('HOSE', 'Sở Giao dịch Chứng khoán TP.HCM', 'VN', 'XSTC'),
  ('HNX', 'Sở Giao dịch Chứng khoán Hà Nội', 'VN', 'HSTC'),
  ('UPCOM', 'Thị trường UPCoM (HNX)', 'VN', 'XHNX'),
  ('HNX_DER', 'Thị trường phái sinh (HNX)', 'VN', 'XHNF'),
  ('HNX_BOND', 'Hệ thống giao dịch trái phiếu doanh nghiệp riêng lẻ (HNX)', 'VN', NULL);

-- Hạn công bố BCTC muộn nhất theo luật, dùng làm ngày "thị trường biết" khi nguồn không có ngày công bố thật.
-- Áp theo ngày kết thúc kỳ. Đã đối chiếu văn bản gốc (12/2026):
--   TT 52/2012/TT-BTC (hiệu lực 01/06/2012–31/12/2015): Điều 7 khoản 1, Điều 10 khoản 2–3
--   TT 155/2015/TT-BTC (hiệu lực 01/01/2016–31/12/2020, áp dụng cả BCTC năm 2020): Điều 8 khoản 1, Điều 11 khoản 2–3
--   TT 96/2020/TT-BTC (hiệu lực từ 01/01/2021): Điều 10 khoản 1, Điều 14 khoản 2–3; các thông tư sửa đổi
--   68/2024, 18/2025, 08/2026 không sửa hai điều này.
-- Phạm vi 'separate' = công ty không có công ty con; 'parent' và 'consolidated' = báo cáo riêng và hợp nhất của công ty mẹ.
-- Kỳ kết thúc trước 01/06/2012 chưa có quy tắc: BCTC thiếu ngày công bố của các kỳ đó không dùng được cho truy vấn
-- đúng thời điểm (quy tắc chất lượng STMT_NO_AVAIL đếm số này).
INSERT INTO fin.disclosure_deadline (period_kind, scope, reviewed, days_after_period_end, valid_from, valid_to, legal_basis, note) VALUES
  ('quarter',   'separate',     false, 20, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 10 khoản 3', NULL),
  ('quarter',   'parent',       false, 45, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 10 khoản 3', 'công ty mẹ hoặc đơn vị kế toán cấp trên'),
  ('quarter',   'consolidated', false, 45, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 10 khoản 3', 'công ty mẹ hoặc đơn vị kế toán cấp trên'),
  ('half_year', 'separate',     false, 45, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 10 khoản 2', NULL),
  ('half_year', 'parent',       false, 60, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 10 khoản 2', 'công ty mẹ hoặc đơn vị kế toán cấp trên'),
  ('half_year', 'consolidated', false, 60, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 10 khoản 2', 'công ty mẹ hoặc đơn vị kế toán cấp trên'),
  ('year',      'separate',     false, 90, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 7 khoản 1', NULL),
  ('year',      'parent',       false, 90, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 7 khoản 1', NULL),
  ('year',      'consolidated', false, 90, '2012-06-01', '2016-01-01', 'TT 52/2012/TT-BTC, Điều 7 khoản 1', NULL),
  ('quarter',   'separate',     false, 20, '2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 11 khoản 3', NULL),
  ('quarter',   'parent',       false, 30, '2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 11 khoản 3', 'mức gia hạn tối đa (cần UBCKNN chấp thuận); lấy mức muộn nhất để tránh dùng số trước khi công bố'),
  ('quarter',   'consolidated', false, 30, '2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 11 khoản 3', 'mức gia hạn tối đa (cần UBCKNN chấp thuận)'),
  ('half_year', 'separate',     false, 45, '2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 11 khoản 2', NULL),
  ('half_year', 'parent',       false, 60, '2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 11 khoản 2', 'mức gia hạn tối đa (cần UBCKNN chấp thuận)'),
  ('half_year', 'consolidated', false, 60, '2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 11 khoản 2', 'mức gia hạn tối đa (cần UBCKNN chấp thuận)'),
  ('year',      'separate',     false, 90, '2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 8 khoản 1', NULL),
  ('year',      'parent',       false, 100,'2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 8 khoản 1', 'mức gia hạn tối đa (cần UBCKNN chấp thuận)'),
  ('year',      'consolidated', false, 100,'2016-01-01', '2021-01-01', 'TT 155/2015/TT-BTC, Điều 8 khoản 1', 'mức gia hạn tối đa (cần UBCKNN chấp thuận)'),
  ('quarter',   'separate',     false, 20, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 3', NULL),
  ('quarter',   'parent',       false, 30, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 3', 'công ty mẹ hoặc đơn vị kế toán cấp trên'),
  ('quarter',   'consolidated', false, 30, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 3', 'công ty mẹ hoặc đơn vị kế toán cấp trên'),
  ('quarter',   'separate',     true,  45, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 3', 'BCTC quý đã soát xét'),
  ('quarter',   'parent',       true,  45, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 3', 'BCTC quý đã soát xét'),
  ('quarter',   'consolidated', true,  45, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 3', 'BCTC quý đã soát xét'),
  ('half_year', 'separate',     false, 45, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 2', NULL),
  ('half_year', 'parent',       false, 60, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 2', 'công ty mẹ hoặc đơn vị kế toán cấp trên'),
  ('half_year', 'consolidated', false, 60, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 14 khoản 2', 'công ty mẹ hoặc đơn vị kế toán cấp trên'),
  ('year',      'separate',     false, 90, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 10 khoản 1', NULL),
  ('year',      'parent',       false, 90, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 10 khoản 1', NULL),
  ('year',      'consolidated', false, 90, '2021-01-01', NULL, 'TT 96/2020/TT-BTC, Điều 10 khoản 1', NULL);

-- Một số chỉ tiêu dùng chung mà lớp phân tích cần. Toàn bộ danh mục theo các mẫu BCTC được nạp ở bước nạp dữ liệu.
INSERT INTO fin.line_item (code, template, statement, name_vi, name_en, vas_code, measure, is_subtotal, sort_order) VALUES
  ('BS.TOTAL_ASSETS',      'common', 'BS', 'Tổng tài sản', 'Total assets', '270', 'stock', true, 270),
  ('BS.TOTAL_LIABILITIES', 'common', 'BS', 'Nợ phải trả', 'Total liabilities', '300', 'stock', true, 300),
  ('BS.EQUITY_TOTAL',      'common', 'BS', 'Vốn chủ sở hữu', 'Total equity', '400', 'stock', true, 400),
  ('BS.NCI',               'common', 'BS', 'Lợi ích cổ đông không kiểm soát', 'Non-controlling interests', '429', 'stock', false, 429),
  ('BS.TOTAL_RESOURCES',   'common', 'BS', 'Tổng nguồn vốn', 'Total liabilities and equity', '440', 'stock', true, 440),
  ('IS.REVENUE',           'common', 'IS', 'Doanh thu thuần (hoặc tổng thu nhập hoạt động)', 'Net revenue', '10', 'flow', false, 10),
  ('IS.NPAT',              'common', 'IS', 'Lợi nhuận sau thuế', 'Net profit after tax', '60', 'flow', false, 60),
  ('IS.NPAT_PARENT',       'common', 'IS', 'Lợi nhuận sau thuế của cổ đông công ty mẹ', 'NPAT attributable to parent', '61', 'flow', false, 61);

-- ---------- Data contract và quy tắc chất lượng ----------
INSERT INTO gov.data_contract (contract_id, title, version, spec) VALUES
('valuation-core', 'Dữ liệu chuẩn cho định giá, backtest và danh mục', '1.0.0', '{
  "sla": {"price_eod": "trong buổi tối của ngày giao dịch", "financial_statement": "trong 1 ngày làm việc sau khi công bố"},
  "usage": "phân tích cá nhân; không chia sẻ ra ngoài",
  "source_priority": ["manual", "finlens", "widata"],
  "conflict_policy": "lệch vượt ngưỡng: không ghi vào lõi, cách ly, cảnh báo"
}');

INSERT INTO gov.dq_rule (rule_code, dimension, dataset, description, severity, tolerance, contract_id) VALUES
  ('PRICE_JUMP',      'outliers',     'price_eod', 'Giá đóng cửa thay đổi quá 15% so với phiên trước mà không có sự kiện doanh nghiệp', 'warn', 0.001, 'valuation-core'),
  ('PRICE_STALE',     'timeliness',   'price_eod', 'Công cụ đang niêm yết không có giá ở phiên gần nhất', 'warn', 0.01, 'valuation-core'),
  ('BS_BALANCE',      'errors',       'financial_statement', 'Tổng tài sản khác tổng nguồn vốn quá 1 triệu đồng', 'warn', 0.005, 'valuation-core'),
  ('CONFLICT_OPEN',   'duplicates',   'all', 'Số xung đột nguồn đang mở', 'critical', 0, 'valuation-core'),
  ('DELISTED_COVER',  'biases',       'price_eod', 'Mã đã huỷ niêm yết không có lịch sử giá', 'info', NULL, 'valuation-core'),
  ('STMT_NO_AVAIL',   'completeness', 'financial_statement', 'BCTC thiếu ngày công bố và không có hạn công bố áp dụng (kỳ trước 01/06/2012): không dùng được cho truy vấn đúng thời điểm', 'info', NULL, 'valuation-core');

-- Chạy các quy tắc: ghi cờ vào dq_result và chỉ số vào dq_metric
CREATE OR REPLACE FUNCTION gov.run_dq(p_as_of date DEFAULT current_date) RETURNS SETOF gov.dq_metric LANGUAGE plpgsql AS $$
DECLARE n_checked bigint; n_failed bigint; tol numeric; last_day date;
BEGIN
  -- PRICE_JUMP: |close/close_trước - 1| > 15% và không có sự kiện doanh nghiệp tại ngày đó
  WITH p AS (SELECT instrument_id, trade_date, close,
                    lag(close) OVER (PARTITION BY instrument_id ORDER BY trade_date) AS prev
             FROM mart.price_eod_best WHERE trade_date > p_as_of - 30 AND trade_date <= p_as_of),
  f AS (INSERT INTO gov.dq_result (rule_code, record_key, detail)
        SELECT 'PRICE_JUMP', jsonb_build_object('instrument_id', instrument_id, 'trade_date', trade_date),
               jsonb_build_object('close', close, 'prev', prev)
        FROM p WHERE prev IS NOT NULL AND abs(close / prev - 1) > 0.15
          AND NOT EXISTS (SELECT 1 FROM mkt.corporate_action c WHERE c.instrument_id = p.instrument_id AND c.ex_date = p.trade_date)
        RETURNING 1)
  SELECT (SELECT count(*) FROM p WHERE prev IS NOT NULL), (SELECT count(*) FROM f) INTO n_checked, n_failed;
  SELECT tolerance INTO tol FROM gov.dq_rule WHERE rule_code = 'PRICE_JUMP';
  INSERT INTO gov.dq_metric (rule_code, checked, failed, status)
  VALUES ('PRICE_JUMP', n_checked, n_failed, CASE WHEN n_failed = 0 THEN 'pass' WHEN n_failed <= tol * n_checked THEN 'warn' ELSE 'fail' END);

  -- PRICE_STALE: công cụ đang niêm yết thiếu giá ở phiên gần nhất có dữ liệu
  SELECT max(trade_date) INTO last_day FROM mkt.price_eod WHERE trade_date <= p_as_of;
  WITH l AS (SELECT * FROM mart.listing_on(last_day) WHERE instrument_type IN ('equity','fund','warrant','future')),
  f AS (INSERT INTO gov.dq_result (rule_code, record_key, detail)
        SELECT 'PRICE_STALE', jsonb_build_object('instrument_id', l.instrument_id, 'trade_date', last_day), jsonb_build_object('ticker', l.ticker)
        FROM l WHERE NOT EXISTS (SELECT 1 FROM mkt.price_eod p WHERE p.instrument_id = l.instrument_id AND p.trade_date = last_day)
        RETURNING 1)
  SELECT (SELECT count(*) FROM l), (SELECT count(*) FROM f) INTO n_checked, n_failed;
  INSERT INTO gov.dq_metric (rule_code, checked, failed, status)
  VALUES ('PRICE_STALE', n_checked, n_failed, CASE WHEN n_failed = 0 THEN 'pass' WHEN n_failed <= 0.01 * n_checked THEN 'warn' ELSE 'fail' END);

  -- BS_BALANCE: tổng tài sản so với tổng nguồn vốn (hoặc nợ + vốn chủ)
  WITH b AS (
    SELECT s.statement_id,
           max(v.value) FILTER (WHERE li.code = 'BS.TOTAL_ASSETS') AS lhs,
           COALESCE(max(v.value) FILTER (WHERE li.code = 'BS.TOTAL_RESOURCES'),
                    max(v.value) FILTER (WHERE li.code = 'BS.TOTAL_LIABILITIES') + max(v.value) FILTER (WHERE li.code = 'BS.EQUITY_TOTAL')) AS rhs
    FROM fin.financial_statement s JOIN fin.statement_value v USING (statement_id) JOIN fin.line_item li USING (line_item_id)
    WHERE s.superseded_at IS NULL GROUP BY s.statement_id),
  f AS (INSERT INTO gov.dq_result (rule_code, record_key, detail)
        SELECT 'BS_BALANCE', jsonb_build_object('statement_id', statement_id), jsonb_build_object('assets', lhs, 'resources', rhs)
        FROM b WHERE lhs IS NOT NULL AND rhs IS NOT NULL AND abs(lhs - rhs) > 1000000 RETURNING 1)
  SELECT (SELECT count(*) FROM b WHERE lhs IS NOT NULL AND rhs IS NOT NULL), (SELECT count(*) FROM f) INTO n_checked, n_failed;
  INSERT INTO gov.dq_metric (rule_code, checked, failed, status)
  VALUES ('BS_BALANCE', n_checked, n_failed, CASE WHEN n_failed = 0 THEN 'pass' WHEN n_failed <= 0.005 * n_checked THEN 'warn' ELSE 'fail' END);

  -- CONFLICT_OPEN
  SELECT count(*), count(*) FILTER (WHERE status = 'open') INTO n_checked, n_failed FROM gov.source_conflict;
  INSERT INTO gov.dq_metric (rule_code, checked, failed, status)
  VALUES ('CONFLICT_OPEN', n_checked, n_failed, CASE WHEN n_failed = 0 THEN 'pass' ELSE 'fail' END);

  -- STMT_NO_AVAIL: BCTC hiện hành không xác định được ngày thị trường biết
  WITH a AS (SELECT statement_id, available_from FROM mart.statement_availability WHERE superseded_at IS NULL),
  f AS (INSERT INTO gov.dq_result (rule_code, record_key, detail)
        SELECT 'STMT_NO_AVAIL', jsonb_build_object('statement_id', statement_id), '{}'::jsonb
        FROM a WHERE available_from IS NULL RETURNING 1)
  SELECT (SELECT count(*) FROM a), (SELECT count(*) FROM f) INTO n_checked, n_failed;
  INSERT INTO gov.dq_metric (rule_code, checked, failed, status)
  VALUES ('STMT_NO_AVAIL', n_checked, n_failed, CASE WHEN n_failed = 0 THEN 'pass' ELSE 'warn' END);

  RETURN QUERY SELECT * FROM gov.dq_metric m WHERE m.measured_at = now();
END $$;

-- ---------- Data catalogue: English descriptions inside the database (FDB-ADR-16) ----------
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
