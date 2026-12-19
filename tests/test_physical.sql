-- Kiểm thử mô hình vật lý với dữ liệu giả lập (tự ROLLBACK). Đơn vị nhập BCTC: tỷ đồng (nhân 1e9).
\set ON_ERROR_STOP 1
\pset format unaligned
\pset tuples_only on
BEGIN;
CREATE SCHEMA t;
CREATE TABLE t.result (n serial, name text, ok boolean, detail text);
CREATE FUNCTION t.eq(p_name text, p_got numeric, p_exp numeric, p_tol numeric DEFAULT 1e-9) RETURNS void LANGUAGE sql AS $$
  INSERT INTO t.result (name, ok, detail) VALUES (p_name,
    p_got IS NOT NULL AND abs(p_got - p_exp) <= p_tol * GREATEST(abs(p_exp), 1), format('got %s, expected %s', p_got, p_exp)) $$;
CREATE FUNCTION t.ok(p_name text, p_cond boolean) RETURNS void LANGUAGE sql AS $$
  INSERT INTO t.result (name, ok, detail) VALUES (p_name, COALESCE(p_cond, false), '') $$;
-- câu lệnh phải bị database chặn
CREATE FUNCTION t.rejects(p_name text, p_sql text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE p_sql; INSERT INTO t.result (name, ok, detail) VALUES (p_name, false, 'không bị chặn');
  EXCEPTION WHEN OTHERS THEN INSERT INTO t.result (name, ok, detail) VALUES (p_name, true, SQLERRM); END;
END $$;

-- ===================== 1. Định danh =====================
SELECT t.ok('ISIN hợp lệ được chấp nhận (US0378331005)', ref.isin_is_valid('US0378331005'));
SELECT t.ok('ISIN sai chữ số kiểm tra bị nhận ra', NOT ref.isin_is_valid('US0378331006'));

INSERT INTO ref.organization (organization_id, legal_name, short_name, org_type, tax_code) OVERRIDING SYSTEM VALUE VALUES
  (1, 'CTCP Tập đoàn Hòa Phát', 'Hòa Phát', 'corporate', '0900189284'),
  (2, 'CTCP ABC', 'ABC', 'corporate', NULL),
  (3, 'CTCP Cũ', 'Cũ', 'corporate', NULL),
  (4, 'CTCP Mới', 'Mới', 'corporate', NULL),
  (5, 'CTCP Chứng khoán X', 'CKX', 'securities', NULL);
INSERT INTO ref.instrument (instrument_id, instrument_type, issuer_id, name) OVERRIDING SYSTEM VALUE VALUES
  (1, 'equity', 1, 'Cổ phiếu HPG'), (2, 'equity', 2, 'Cổ phiếu ABC'), (3, 'equity', 3, 'Cổ phiếu cũ'), (4, 'equity', 4, 'Cổ phiếu mới');
INSERT INTO ref.listing (instrument_id, exchange_code, ticker, valid_from, valid_to, end_reason) VALUES
  (1, 'HOSE', 'HPG', '2007-11-15', NULL, NULL),
  (2, 'UPCOM', 'ABC', '2015-01-05', '2020-06-01', 'exchange_transfer'),
  (2, 'HNX',   'ABC', '2020-06-01', NULL, NULL),
  (3, 'HOSE',  'SNO', '2010-01-04', '2015-07-01', 'delisted'),
  (4, 'HOSE',  'SNO', '2018-03-01', NULL, NULL);
SELECT t.rejects('Ticker trùng trên cùng sàn và thời gian bị chặn',
  $$INSERT INTO ref.listing (instrument_id, exchange_code, ticker, valid_from) VALUES (2, 'HOSE', 'HPG', '2024-01-01')$$);
SELECT t.rejects('Một công cụ hai niêm yết chính cùng lúc bị chặn',
  $$INSERT INTO ref.listing (instrument_id, exchange_code, ticker, valid_from) VALUES (1, 'HNX', 'HPX', '2024-01-01')$$);
SELECT t.ok('Chuyển sàn: ABC ở UPCOM năm 2019', (SELECT exchange_code FROM mart.listing_on('2019-12-31') WHERE instrument_id = 2) = 'UPCOM');
SELECT t.ok('Chuyển sàn: ABC ở HNX năm 2021, cùng instrument_id', (SELECT exchange_code FROM mart.listing_on('2021-01-04') WHERE instrument_id = 2) = 'HNX');
SELECT t.ok('Mã SNO năm 2012 thuộc công ty cũ (không survivorship)', (SELECT instrument_id FROM mart.listing_on('2012-06-01') WHERE ticker = 'SNO') = 3);
SELECT t.ok('Mã SNO năm 2020 thuộc công ty mới', (SELECT instrument_id FROM mart.listing_on('2020-06-01') WHERE ticker = 'SNO') = 4);
SELECT t.rejects('Giá âm bị chặn', $$INSERT INTO mkt.price_eod (instrument_id, trade_date, source_id, close) VALUES (1, '2026-01-02', 'widata', -1)$$);
SELECT t.rejects('Thấp nhất lớn hơn cao nhất bị chặn',
  $$INSERT INTO mkt.price_eod (instrument_id, trade_date, source_id, close, high, low) VALUES (1, '2026-01-02', 'widata', 10, 9, 11)$$);

-- ===================== 2. Xung đột nguồn: tập phẳng (giá) =====================
INSERT INTO stg.staging_record (source_id, dataset, record_key, payload) VALUES
  ('widata',  'price_eod', '{"instrument_id":1,"trade_date":"2026-12-01"}', '{"close":28000,"volume":1000000}'),
  ('finlens', 'price_eod', '{"instrument_id":1,"trade_date":"2026-12-01"}', '{"close":28000,"volume":1000000}'),
  ('widata',  'price_eod', '{"instrument_id":1,"trade_date":"2026-12-02"}', '{"close":28100,"volume":1200000}'),
  ('finlens', 'price_eod', '{"instrument_id":1,"trade_date":"2026-12-02"}', '{"close":28108,"volume":1200000}'),
  ('widata',  'price_eod', '{"instrument_id":1,"trade_date":"2026-12-03"}', '{"close":28500,"volume":900000}'),
  ('widata',  'price_eod', '{"instrument_id":1,"trade_date":"2026-12-04"}', '{"close":29000,"volume":800000}');
SELECT * FROM stg.promote('price_eod') \g /dev/null
-- FinLens đến sau cho ngày 03 và 04, lệch vượt ngưỡng
INSERT INTO stg.staging_record (source_id, dataset, record_key, payload) VALUES
  ('finlens', 'price_eod', '{"instrument_id":1,"trade_date":"2026-12-03"}', '{"close":29100,"volume":900000}'),
  ('finlens', 'price_eod', '{"instrument_id":1,"trade_date":"2026-12-04"}', '{"close":29600,"volume":800000}');
SELECT * FROM stg.promote('price_eod') \g /dev/null

SELECT t.eq('Hai nguồn khớp: lưu cả hai dòng', (SELECT count(*) FROM mkt.price_eod WHERE trade_date = '2026-12-01'), 2);
SELECT t.eq('Lệch trong ngưỡng (0,03%): lưu cả hai dòng', (SELECT count(*) FROM mkt.price_eod WHERE trade_date = '2026-12-02'), 2);
SELECT t.eq('Analysis uses FinLens before WiData within the threshold (FDB-ADR-9)', (SELECT close FROM mart.price_eod_best WHERE trade_date = '2026-12-02'), 28108);
SELECT t.eq('Lệch vượt ngưỡng: lõi không còn số ngày 03 (WiData bị rút về)', (SELECT count(*) FROM mkt.price_eod WHERE trade_date = '2026-12-03'), 0);
SELECT t.eq('Khu cách ly giữ cả hai giá trị ngày 03',
  (SELECT count(*) FROM stg.staging_record WHERE record_key->>'trade_date' = '2026-12-03' AND status = 'quarantined'), 2);
SELECT t.eq('Có xung đột mở cho ngày 03 và 04', (SELECT count(*) FROM gov.source_conflict WHERE status = 'open' AND dataset = 'price_eod'), 2);
SELECT t.eq('Có cảnh báo cho từng xung đột', (SELECT count(*) FROM gov.alert WHERE alert_type = 'source_conflict'), 2);
SELECT t.eq('Việc rút được ghi nhật ký WITHDRAW', (SELECT count(*) FROM gov.change_log WHERE operation = 'WITHDRAW' AND table_name LIKE 'mkt.price_eod%'), 2);
SELECT t.rejects('Đóng xung đột thiếu bằng chứng bị chặn',
  $$UPDATE gov.source_conflict SET status = 'resolved', resolution = 'chose_source', chosen_source = 'widata', resolved_at = now()
    WHERE record_key->>'trade_date' = '2026-12-03'$$);
-- Giải quyết: ngày 03 chọn WiData; ngày 04 nhập giá trị thứ ba
SELECT gov.resolve_conflict((SELECT conflict_id FROM gov.source_conflict WHERE record_key->>'trade_date' = '2026-12-03'),
       'chose_source', 'widata', NULL, 'Đối chiếu bảng giá HOSE', 'https://example.com/hose-20261203') \g /dev/null
SELECT gov.resolve_conflict((SELECT conflict_id FROM gov.source_conflict WHERE record_key->>'trade_date' = '2026-12-04'),
       'manual_value', NULL, 29050, 'Giá đóng cửa trên bản tin HOSE', 'https://example.com/hose-20261204') \g /dev/null
SELECT t.eq('Sau khi chọn nguồn: lõi có giá WiData ngày 03', (SELECT close FROM mkt.price_eod WHERE trade_date = '2026-12-03' AND source_id = 'widata'), 28500);
SELECT t.eq('Sau khi nhập tay: lõi có giá nguồn manual ngày 04', (SELECT close FROM mkt.price_eod WHERE trade_date = '2026-12-04' AND source_id = 'manual'), 29050);
SELECT t.eq('Phân tích ưu tiên giá trị đã giải quyết', (SELECT close FROM mart.price_eod_best WHERE trade_date = '2026-12-04'), 29050);
SELECT t.eq('Không còn bản ghi cách ly', (SELECT count(*) FROM stg.staging_record WHERE status = 'quarantined'), 0);

-- ===================== 3. Xung đột nguồn: BCTC và đúng thời điểm =====================
CREATE FUNCTION t.stmt(p_src text, p_year int, p_period text, p_end date, p_basis text, p_pub date, p_vals jsonb,
                       p_audit text DEFAULT 'unaudited') RETURNS void
LANGUAGE sql AS $$
  INSERT INTO stg.staging_record (source_id, dataset, record_key, payload)
  SELECT p_src, 'financial_statement',
         jsonb_build_object('issuer_id', 1, 'fiscal_year', p_year, 'fiscal_period', p_period, 'scope', 'consolidated'),
         jsonb_build_object('issuer_id', 1, 'fiscal_year', p_year, 'fiscal_period', p_period, 'scope', 'consolidated',
           'period_end', p_end, 'period_basis', p_basis, 'template', 'corporate', 'published_date', p_pub, 'audit_status', p_audit,
           'values', (SELECT jsonb_object_agg(li.line_item_id::text, (e.value)::numeric * 1e9)
                      FROM jsonb_each_text(p_vals) e JOIN fin.line_item li ON li.code = e.key))
$$;
SELECT t.stmt('widata', 2025, 'Q1', '2025-03-31', 'ytd', '2025-04-25', '{"IS.REVENUE":35000,"IS.NPAT_PARENT":3000}');
SELECT t.stmt('widata', 2025, 'Q2', '2025-06-30', 'ytd', '2025-07-25', '{"IS.REVENUE":72000,"IS.NPAT_PARENT":6500}');
SELECT t.stmt('widata', 2025, 'Q3', '2025-09-30', 'ytd', '2025-10-25', '{"IS.REVENUE":110000,"IS.NPAT_PARENT":10500,"BS.EQUITY_TOTAL":120000,"BS.NCI":2000,"BS.TOTAL_ASSETS":220000,"BS.TOTAL_RESOURCES":220000}');
SELECT t.stmt('widata', 2025, 'FY', '2025-12-31', 'discrete', '2026-03-20', '{"IS.REVENUE":150000,"IS.NPAT_PARENT":15000,"BS.EQUITY_TOTAL":125000,"BS.NCI":2000}');
SELECT t.stmt('widata', 2026, 'Q1', '2026-03-31', 'discrete', '2026-04-25', '{"IS.REVENUE":41000,"IS.NPAT_PARENT":4200,"BS.EQUITY_TOTAL":128000,"BS.NCI":2000}');
SELECT t.stmt('widata', 2026, 'Q2', '2026-06-30', 'discrete', NULL,         '{"IS.REVENUE":42000,"IS.NPAT_PARENT":4600,"BS.EQUITY_TOTAL":132000,"BS.NCI":2000}');
SELECT t.stmt('widata', 2026, 'Q3', '2026-09-30', 'discrete', '2026-10-25', '{"IS.REVENUE":43000,"IS.NPAT_PARENT":5000,"BS.EQUITY_TOTAL":136000,"BS.NCI":2000,"BS.TOTAL_ASSETS":250000,"BS.TOTAL_RESOURCES":251000}');
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT t.eq('Q4/2025 suy từ cả năm (LNST công ty mẹ)',
  (SELECT value / 1e9 FROM mart.quarter_values_asof('2026-12-01') WHERE fiscal_year = 2025 AND quarter = 4 AND code = 'IS.NPAT_PARENT' AND derived), 4500);
SELECT t.eq('Q2/2025 tách từ luỹ kế', (SELECT value / 1e9 FROM mart.quarter_values_asof('2026-12-01') WHERE fiscal_year = 2025 AND quarter = 2 AND code = 'IS.NPAT_PARENT'), 3500);
SELECT t.eq('TTM LNST công ty mẹ đến Q3/2026', (SELECT npat_parent_ttm / 1e9 FROM mart.fundamentals_asof('2026-12-01')), 18300);
SELECT t.eq('ROE TTM (vốn chủ công ty mẹ bình quân)', (SELECT roe_ttm FROM mart.fundamentals_asof('2026-12-01')), 18300.0 / 126000);
SELECT t.ok('Thiếu ngày công bố Q2/2026 hợp nhất: dùng hạn TT96 Điều 14 (30/6 + 30 ngày)',
  (SELECT available_from FROM mart.statement_availability WHERE fiscal_year = 2026 AND fiscal_period = 'Q2') = '2026-07-30');
SELECT t.ok('Ngày 20/10/2026 chưa có Q3: dùng Q2', (SELECT quarter FROM mart.fundamentals_asof('2026-10-20')) = 2);
-- FinLens Q3/2026: LNST lệch 0,5 triệu đồng (trong ngưỡng), doanh thu lệch 100 tỷ (vượt ngưỡng)
-- FinLens gives no published date and no audit status, and here omits BS.NCI (FDB-ADR-42).
-- Q1/2026 matches WiData, so both versions stay in the core; Q3/2026 differs on revenue.
SELECT t.stmt('finlens', 2026, 'Q1', '2026-03-31', 'discrete', NULL, '{"IS.REVENUE":41000,"IS.NPAT_PARENT":4200,"BS.EQUITY_TOTAL":128000}', NULL);
SELECT t.stmt('finlens', 2026, 'Q3', '2026-09-30', 'discrete', NULL, '{"IS.REVENUE":43100,"IS.NPAT_PARENT":5000.0005,"BS.EQUITY_TOTAL":136000,"BS.TOTAL_ASSETS":250000,"BS.TOTAL_RESOURCES":251000}', NULL);
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT t.eq('BCTC lệch: chỉ một chỉ tiêu tạo xung đột', (SELECT count(*) FROM gov.source_conflict WHERE dataset = 'financial_statement' AND status = 'open'), 1);
SELECT t.eq('BCTC Q3/2026 của WiData bị rút khỏi lõi',
  (SELECT count(*) FROM fin.financial_statement WHERE fiscal_year = 2026 AND fiscal_period = 'Q3'), 0);
SELECT t.ok('Trong lúc chờ quyết định, định giá dùng Q2', (SELECT quarter FROM mart.fundamentals_asof('2026-12-01')) = 2);
SELECT gov.resolve_conflict((SELECT conflict_id FROM gov.source_conflict WHERE dataset = 'financial_statement' AND status = 'open'),
       'manual_value', NULL, 43000e9, 'Theo BCTC trên website doanh nghiệp', 'https://example.com/hpg-q3-2026.pdf') \g /dev/null
SELECT t.ok('Sau khi giải quyết: BCTC Q3/2026 nguồn manual vào lõi',
  (SELECT source_id FROM fin.financial_statement WHERE fiscal_year = 2026 AND fiscal_period = 'Q3') = 'manual');
CREATE FUNCTION t.q3val(p_code text) RETURNS TABLE (value numeric, source_id text) LANGUAGE sql AS $$
  SELECT v.value / 1e9, v.source_id FROM fin.financial_statement s JOIN fin.statement_value v USING (statement_id)
  JOIN fin.line_item li USING (line_item_id) WHERE s.fiscal_year = 2026 AND s.fiscal_period = 'Q3' AND li.code = p_code $$;
SELECT t.ok('Resolved Q3/2026: BS.NCI that FinLens omits falls back to WiData, source recorded',
  (SELECT value = 2000 AND source_id = 'widata' FROM t.q3val('BS.NCI')));
SELECT t.ok('Resolved Q3/2026: revenue is the manual value, source manual', (SELECT value = 43000 AND source_id = 'manual' FROM t.q3val('IS.REVENUE')));
SELECT t.ok('Resolved Q3/2026: NPAT within the threshold comes from FinLens', (SELECT value = 5000.0005 AND source_id = 'finlens' FROM t.q3val('IS.NPAT_PARENT')));
SELECT t.ok('Resolved Q3/2026: audit status falls back to WiData, period basis from FinLens, no published date of its own',
  (SELECT published_date IS NULL AND audit_status = 'unaudited'
          AND field_source = '{"audit_status":"widata","period_basis":"finlens","period_end":"finlens","template":"finlens"}'::jsonb
   FROM fin.financial_statement WHERE fiscal_year = 2026 AND fiscal_period = 'Q3'));
SELECT t.ok('Resolved Q3/2026 dated by WiData''s original version (withdrawn to quarantine): 25/10/2026',
  (SELECT available_from = '2026-10-25' AND available_basis = 'widata_original' AND published_date_source = 'widata'
   FROM mart.statement_availability WHERE fiscal_year = 2026 AND fiscal_period = 'Q3' AND issuer_id = 1));
SELECT t.ok('FinLens Q1/2026 without published date: market-knew date from WiData (25/04/2026)',
  (SELECT available_from = '2026-04-25' AND published_date_source = 'widata' AND audit_status_used = 'unaudited'
   FROM mart.statement_availability WHERE source_id = 'finlens' AND fiscal_year = 2026 AND fiscal_period = 'Q1'));
SELECT t.ok('Both Q1/2026 versions in the core: analysis takes NPAT from FinLens and BS.NCI from WiData',
  (SELECT bool_and(CASE code WHEN 'IS.NPAT_PARENT' THEN source_id = 'finlens' WHEN 'BS.NCI' THEN source_id = 'widata' END)
          AND count(*) = 2
   FROM mart.statement_value_asof('2026-12-01') WHERE fiscal_year = 2026 AND fiscal_period = 'Q1' AND code IN ('IS.NPAT_PARENT','BS.NCI')));
SELECT t.ok('Statement header at a date names the source of each field',
  (SELECT published_date = '2026-04-25' AND field_source->>'published_date' = 'widata' AND field_source->>'period_basis' = 'finlens'
   FROM mart.statement_asof('2026-12-01') WHERE fiscal_year = 2026 AND fiscal_period = 'Q1'));
SELECT t.eq('Doanh thu TTM dùng giá trị đã giải quyết', (SELECT revenue_ttm / 1e9 FROM mart.fundamentals_asof('2026-12-01')), 166000);
SELECT t.eq('Phiên bản BCTC: nguồn cập nhật lại tạo phiên bản 2, giữ phiên bản 1', 0, 0);
SELECT t.stmt('widata', 2025, 'FY', '2025-12-31', 'discrete', '2026-04-10', '{"IS.REVENUE":150000,"IS.NPAT_PARENT":15100,"BS.EQUITY_TOTAL":125000,"BS.NCI":2000}');
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT t.eq('Điều chỉnh BCTC 2025: còn 2 phiên bản', (SELECT count(*) FROM fin.financial_statement WHERE fiscal_year = 2025 AND fiscal_period = 'FY'), 2);
SELECT t.eq('Đúng thời điểm: ngày 01/04/2026 thấy bản đầu (15.000 tỷ)',
  (SELECT value / 1e9 FROM mart.statement_value_asof('2026-04-01') WHERE fiscal_period = 'FY' AND fiscal_year = 2025 AND code = 'IS.NPAT_PARENT'), 15000);
SELECT t.eq('Đúng thời điểm: ngày 01/05/2026 thấy bản điều chỉnh (15.100 tỷ)',
  (SELECT value / 1e9 FROM mart.statement_value_asof('2026-05-01') WHERE fiscal_period = 'FY' AND fiscal_year = 2025 AND code = 'IS.NPAT_PARENT'), 15100);
SELECT t.eq('Phiên bản cũ đánh dấu bị thay, ghi nhật ký UPDATE',
  (SELECT count(*) FROM gov.change_log WHERE table_name = 'fin.financial_statement' AND operation = 'UPDATE'), 1);
DELETE FROM t.result WHERE name LIKE 'Phiên bản BCTC:%';
-- Undated versions (FDB-ADR-44): issuer 4, FY2025. WiData v1 published 20/03/2026; FinLens v1 and a restated v2
-- without dates, v2 received 01/06/2026; WiData restates (v2) on 10/04/2026.
CREATE FUNCTION t.fy4(p_src text, p_pub date, p_npat numeric, p_audit text) RETURNS bigint LANGUAGE sql AS $$
  SELECT stg.insert_statement(jsonb_build_object('issuer_id', 4, 'fiscal_year', 2025, 'fiscal_period', 'FY', 'scope', 'consolidated',
    'period_end', '2025-12-31', 'period_basis', 'discrete', 'template', 'corporate', 'published_date', p_pub, 'audit_status', p_audit,
    'values', jsonb_build_object((SELECT line_item_id FROM fin.line_item WHERE code = 'IS.NPAT_PARENT')::text, p_npat * 1e9)), p_src, NULL, NULL) $$;
SELECT t.fy4('widata', '2026-03-20', 1000, 'audited'), t.fy4('finlens', NULL, 1000, NULL) \g /dev/null
SELECT t.fy4('finlens', NULL, 1100, NULL) \g /dev/null
UPDATE fin.financial_statement SET known_at = '2026-06-01' WHERE issuer_id = 4 AND source_id = 'finlens' AND version_no = 2;
SELECT t.fy4('widata', '2026-04-10', 1100, 'audited') \g /dev/null
CREATE FUNCTION t.npat4(p_date date) RETURNS text LANGUAGE sql AS $$
  SELECT trunc(value / 1e9) || ':' || source_id FROM mart.statement_value_asof(p_date) WHERE issuer_id = 4 AND code = 'IS.NPAT_PARENT' $$;
SELECT t.ok('FinLens first version without a date: WiData original date 20/03/2026, unchanged after WiData restates',
  (SELECT available_from = '2026-03-20' AND available_basis = 'widata_original'
   FROM mart.statement_availability WHERE issuer_id = 4 AND source_id = 'finlens' AND version_no = 1));
SELECT t.ok('FinLens restated version without a date: available from when findb received it (01/06/2026)',
  (SELECT available_from = '2026-06-01' AND available_basis = 'known_at'
   FROM mart.statement_availability WHERE issuer_id = 4 AND source_id = 'finlens' AND version_no = 2));
SELECT t.ok('No look-ahead: 25/03/2026 and 01/05/2026 use FinLens version 1 (1,000); 15/06/2026 uses version 2 (1,100)',
  t.npat4('2026-03-25') = '1000:finlens' AND t.npat4('2026-05-01') = '1000:finlens' AND t.npat4('2026-06-15') = '1100:finlens');

-- Period basis (G2): WiData year-to-date vs FinLens discrete for Q2/2026 of issuer 5. Revenue is not compared across
-- bases; total assets differ beyond the threshold. Resolved by choosing WiData.
CREATE FUNCTION t.stg5(p_src text, p_basis text, p_pub date, p_audit text, p_vals jsonb) RETURNS void LANGUAGE sql AS $$
  INSERT INTO stg.staging_record (source_id, dataset, record_key, payload)
  SELECT p_src, 'financial_statement', '{"issuer_id":5,"fiscal_year":2026,"fiscal_period":"Q2","scope":"consolidated"}',
         jsonb_build_object('issuer_id', 5, 'fiscal_year', 2026, 'fiscal_period', 'Q2', 'scope', 'consolidated',
           'period_end', '2026-06-30', 'period_basis', p_basis, 'template', 'corporate', 'published_date', p_pub, 'audit_status', p_audit,
           'values', (SELECT jsonb_object_agg(li.line_item_id::text, (e.value)::numeric * 1e9)
                      FROM jsonb_each_text(p_vals) e JOIN fin.line_item li ON li.code = e.key)) $$;
SELECT t.stg5('widata', 'ytd', '2026-07-20', 'unaudited', '{"IS.REVENUE":30,"BS.TOTAL_ASSETS":500}'),
       t.stg5('finlens', 'discrete', NULL, NULL, '{"IS.REVENUE":16,"BS.TOTAL_ASSETS":510}') \g /dev/null
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT t.ok('Different period bases: only total assets conflict, revenue is not compared',
  (SELECT string_agg(li.code, ',') FROM gov.source_conflict c JOIN fin.line_item li ON li.line_item_id = split_part(c.field, ':', 2)::int
   WHERE c.record_key->>'issuer_id' = '5' AND c.status = 'open') = 'BS.TOTAL_ASSETS');
SELECT gov.resolve_conflict((SELECT conflict_id FROM gov.source_conflict WHERE record_key->>'issuer_id' = '5' AND status = 'open'),
       'chose_source', 'widata', NULL, 'Đối chiếu BCTC gốc', 'https://example.com/x-q2-2026.pdf') \g /dev/null
SELECT t.ok('Resolved to WiData: discrete basis kept, revenue 16 from FinLens (not WiData year-to-date 30), total assets 500 from WiData',
  (SELECT s.period_basis = 'discrete' AND s.source_id = 'manual'
          AND string_agg(li.code || '=' || trunc(v.value / 1e9) || ':' || v.source_id, ' ' ORDER BY li.code)
              = 'BS.TOTAL_ASSETS=500:widata IS.REVENUE=16:finlens'
   FROM fin.financial_statement s JOIN fin.statement_value v USING (statement_id) JOIN fin.line_item li USING (line_item_id)
   WHERE s.issuer_id = 5 GROUP BY s.period_basis, s.source_id));

-- Provenance can be set only through conflict resolution (FDB-ADR-42)
SELECT stg.insert_statement('{"issuer_id":2,"fiscal_year":2024,"fiscal_period":"Q1","scope":"separate","period_end":"2024-03-31",
  "period_basis":"discrete","template":"corporate","field_sources":{"template":"manual"}}'::jsonb
  || jsonb_build_object('values', jsonb_build_object((SELECT line_item_id FROM fin.line_item WHERE code = 'IS.REVENUE')::text, 1),
                        'value_sources', jsonb_build_object((SELECT line_item_id FROM fin.line_item WHERE code = 'IS.REVENUE')::text, 'widata')),
  'finlens', NULL, NULL) \g /dev/null
SELECT t.ok('Loaded statement: provenance in the payload is ignored, every value and field is the loading source''s',
  (SELECT v.source_id = 'finlens' AND s.field_source->>'template' = 'finlens'
   FROM fin.financial_statement s JOIN fin.statement_value v USING (statement_id) WHERE s.issuer_id = 2 AND s.fiscal_year = 2024));
SELECT t.rejects('Loading a statement as source manual is blocked',
  $$SELECT stg.insert_statement('{"issuer_id":2,"fiscal_year":2023,"fiscal_period":"Q1","scope":"separate","period_end":"2023-03-31","period_basis":"discrete","template":"corporate","values":{}}', 'manual', NULL, NULL)$$);
SELECT t.ok('Only app_owner may write resolved provenance (stg.insert_resolved_statement)',
  NOT has_function_privilege('app_loader', 'stg.insert_resolved_statement(jsonb,text,bigint,bigint)', 'EXECUTE')
  AND has_function_privilege('app_owner', 'stg.insert_resolved_statement(jsonb,text,bigint,bigint)', 'EXECUTE'));

-- Non-controlling interests (G5): consolidated without BS.NCI from any source leaves parent equity unknown;
-- a separate statement has none, so parent equity is total equity. Issuer 3, 2025, all four quarters.
CREATE FUNCTION t.q3i(p_scope text, p_q int) RETURNS bigint LANGUAGE sql AS $$
  SELECT stg.insert_statement(jsonb_build_object('issuer_id', 3, 'fiscal_year', 2025, 'fiscal_period', 'Q' || p_q, 'scope', p_scope,
    'period_end', make_date(2025, p_q * 3, 1) + interval '1 month' - interval '1 day', 'period_basis', 'discrete', 'template', 'corporate',
    'published_date', make_date(2025, p_q * 3, 1) + interval '1 month' + interval '19 days', 'audit_status', 'unaudited',
    'values', (SELECT jsonb_object_agg(li.line_item_id::text, e.v * 1e9) FROM (VALUES ('IS.NPAT_PARENT', 10), ('BS.EQUITY_TOTAL', 400)) e(code, v)
               JOIN fin.line_item li ON li.code = e.code)), 'widata', NULL, NULL) $$;
SELECT t.q3i(sc, q) FROM unnest(ARRAY['consolidated','separate']) sc, generate_series(1, 4) q \g /dev/null
SELECT t.ok('Consolidated without BS.NCI: parent equity and ROE unknown; separate: parent equity = total equity',
  (SELECT bool_and(CASE scope WHEN 'consolidated' THEN equity_parent IS NULL AND roe_ttm IS NULL ELSE equity_parent = 400e9 END) AND count(*) = 2
   FROM mart.fundamentals_asof('2026-12-01') WHERE issuer_id = 3));

-- Per-value quarters may mix bases: Q1 discrete (WiData), Q2 year-to-date (FinLens), Q3 discrete (WiData), Q4 from the year (WiData)
CREATE FUNCTION t.rev(p_src text, p_period text, p_end date, p_basis text, p_bn numeric) RETURNS void LANGUAGE sql AS $$
  SELECT stg.insert_statement(jsonb_build_object('issuer_id', 2, 'fiscal_year', 2025, 'fiscal_period', p_period, 'scope', 'consolidated',
    'period_end', p_end, 'period_basis', p_basis, 'template', 'corporate', 'published_date', p_end + 20, 'audit_status', 'unaudited',
    'values', jsonb_build_object((SELECT line_item_id FROM fin.line_item WHERE code = 'IS.REVENUE')::text, p_bn * 1e9)), p_src, NULL, NULL) $$;
SELECT t.rev('widata', 'Q1', '2025-03-31', 'discrete', 10), t.rev('finlens', 'Q2', '2025-06-30', 'ytd', 25),
       t.rev('widata', 'Q3', '2025-09-30', 'discrete', 12), t.rev('widata', 'FY', '2025-12-31', 'discrete', 50) \g /dev/null
SELECT t.ok('Mixed bases: Q2 = 25 - 10 from FinLens and WiData; Q3 = 12; Q4 = 50 - 37',
  (SELECT string_agg(quarter || '=' || trunc(value / 1e9) || ':' || array_to_string(sources, '+'), ' ' ORDER BY quarter)
   FROM mart.quarter_values_asof('2026-12-01') WHERE issuer_id = 2 AND fiscal_year = 2025)
  = '1=10:widata 2=15:finlens+widata 3=12:widata 4=13:finlens+widata');

-- Restatement in a resolved record (FDB-ADR-44): issuer 4, FY2024. FinLens v1 and WiData v1 match; a restated FinLens
-- v2 conflicts; resolved with a manual value. Before findb received v2, analysis keeps the original figures.
CREATE FUNCTION t.stg4(p_src text, p_pub date, p_audit text, p_npat numeric) RETURNS void LANGUAGE sql AS $$
  INSERT INTO stg.staging_record (source_id, dataset, record_key, payload)
  SELECT p_src, 'financial_statement', '{"issuer_id":4,"fiscal_year":2024,"fiscal_period":"FY","scope":"consolidated"}',
         jsonb_build_object('issuer_id', 4, 'fiscal_year', 2024, 'fiscal_period', 'FY', 'scope', 'consolidated',
           'period_end', '2024-12-31', 'period_basis', 'discrete', 'template', 'corporate', 'published_date', p_pub, 'audit_status', p_audit,
           'values', jsonb_build_object((SELECT line_item_id FROM fin.line_item WHERE code = 'IS.NPAT_PARENT')::text, p_npat * 1e9)) $$;
SELECT t.stg4('widata', '2025-03-20', 'audited', 500), t.stg4('finlens', NULL, NULL, 500) \g /dev/null
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT t.stg4('finlens', NULL, NULL, 520) \g /dev/null
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT gov.resolve_conflict((SELECT conflict_id FROM gov.source_conflict WHERE record_key->>'issuer_id' = '4' AND status = 'open'),
       'manual_value', NULL, 520e9, 'Theo BCTC kiểm toán điều chỉnh', 'https://example.com/sno-fy2024-restated.pdf') \g /dev/null
SELECT t.ok('Resolved record from a restated FinLens version: marked, dated by the date findb received it',
  (SELECT from_restatement AND a.available_basis = 'known_at' AND a.available_from = (now() AT TIME ZONE 'Asia/Ho_Chi_Minh')::date
   FROM mart.statement_availability a WHERE issuer_id = 4 AND fiscal_year = 2024 AND source_id = 'manual'));
SELECT t.ok('Before the restatement was received analysis uses the original FinLens figure (500); afterwards the resolved 520',
  (SELECT trunc(value / 1e9) || ':' || source_id FROM mart.statement_value_asof('2025-06-01') WHERE issuer_id = 4 AND fiscal_year = 2024) = '500:finlens'
  AND (SELECT trunc(value / 1e9) || ':' || source_id FROM mart.statement_value_asof((now() AT TIME ZONE 'Asia/Ho_Chi_Minh')::date + 1)
       WHERE issuer_id = 4 AND fiscal_year = 2024) = '520:manual');

-- A loaded payload cannot claim to be a first version: issuer 3, FY2024. A restated FinLens version arrives with
-- "version_no":1 and "from_restatement":false; the resolved record must still be a restatement dated by known_at.
CREATE FUNCTION t.stg3(p_src text, p_pub date, p_audit text, p_npat numeric, p_extra jsonb DEFAULT '{}') RETURNS void LANGUAGE sql AS $$
  INSERT INTO stg.staging_record (source_id, dataset, record_key, payload)
  SELECT p_src, 'financial_statement', '{"issuer_id":3,"fiscal_year":2024,"fiscal_period":"FY","scope":"consolidated"}',
         jsonb_build_object('issuer_id', 3, 'fiscal_year', 2024, 'fiscal_period', 'FY', 'scope', 'consolidated',
           'period_end', '2024-12-31', 'period_basis', 'discrete', 'template', 'corporate', 'published_date', p_pub, 'audit_status', p_audit,
           'values', jsonb_build_object((SELECT line_item_id FROM fin.line_item WHERE code = 'IS.NPAT_PARENT')::text, p_npat * 1e9)) || p_extra $$;
SELECT t.stg3('widata', '2025-03-20', 'audited', 15000), t.stg3('finlens', NULL, NULL, 15000) \g /dev/null
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT t.stg3('finlens', NULL, NULL, 15500, '{"version_no":1,"from_restatement":false,"known_at":"2025-01-01T00:00:00Z"}') \g /dev/null
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT gov.resolve_conflict((SELECT conflict_id FROM gov.source_conflict WHERE record_key->>'issuer_id' = '3' AND status = 'open'),
       'manual_value', NULL, 15500e9, 'Theo BCTC điều chỉnh', 'https://example.com/old-fy2024.pdf') \g /dev/null
SELECT t.ok('Loaded payload claiming version 1: keys dropped; resolved record is a restatement dated by known_at',
  NOT EXISTS (SELECT 1 FROM stg.staging_record WHERE record_key->>'issuer_id' = '3' AND source_id = 'finlens' AND payload ? 'version_no')
  AND (SELECT from_restatement AND available_basis = 'known_at' AND available_from = (now() AT TIME ZONE 'Asia/Ho_Chi_Minh')::date
       FROM mart.statement_availability WHERE issuer_id = 3 AND fiscal_year = 2024 AND source_id = 'manual'));

-- Database roles (sql/09_roles.sql): load as app_loader, resolve as app_owner, read as app_reader
GRANT USAGE ON SCHEMA t TO app_loader, app_owner, app_reader;
GRANT INSERT ON t.result TO app_loader, app_owner, app_reader;
GRANT USAGE ON SEQUENCE t.result_n_seq TO app_loader, app_owner, app_reader;
SET ROLE app_loader;
INSERT INTO stg.staging_record (source_id, dataset, record_key, payload)
SELECT src, 'financial_statement', '{"issuer_id":2,"fiscal_year":2023,"fiscal_period":"FY","scope":"consolidated"}',
       jsonb_build_object('issuer_id', 2, 'fiscal_year', 2023, 'fiscal_period', 'FY', 'scope', 'consolidated', 'period_end', '2023-12-31',
         'period_basis', 'discrete', 'template', 'corporate', 'published_date', pub, 'audit_status', aud,
         'values', jsonb_build_object((SELECT line_item_id FROM fin.line_item WHERE code = 'IS.REVENUE')::text, v * 1e9,
                                      (SELECT line_item_id FROM fin.line_item WHERE code = 'BS.TOTAL_ASSETS')::text, 900e9))
FROM (VALUES ('widata', '2024-03-25'::date, 'audited', 100), ('finlens', NULL, NULL, 130)) x(src, pub, aud, v);
INSERT INTO stg.staging_record (source_id, dataset, record_key, payload) VALUES
  ('widata',  'price_eod', '{"instrument_id":2,"trade_date":"2026-11-30"}', '{"close":10000,"volume":1000}'),
  ('finlens', 'price_eod', '{"instrument_id":2,"trade_date":"2026-11-30"}', '{"close":10002,"volume":1000}');
SELECT * FROM stg.promote('price_eod') \g /dev/null
SELECT * FROM stg.promote_statements() \g /dev/null
SELECT t.ok('app_loader: statements promoted and compared (one conflict on revenue), prices promoted',
  (SELECT count(*) FROM gov.source_conflict WHERE record_key->>'issuer_id' = '2' AND status = 'open') = 1
  AND (SELECT count(*) FROM mkt.price_eod WHERE instrument_id = 2 AND trade_date = '2026-11-30') = 2);
SELECT t.rejects('app_loader cannot write resolved provenance',
  $$SELECT stg.insert_resolved_statement('{"issuer_id":2,"fiscal_year":2022,"fiscal_period":"FY","scope":"separate","period_end":"2022-12-31","period_basis":"discrete","template":"corporate","values":{}}', 'manual', NULL, NULL)$$);
SELECT t.rejects('app_loader cannot resolve a conflict',
  $$SELECT gov.resolve_conflict((SELECT conflict_id FROM gov.source_conflict WHERE record_key->>'issuer_id' = '2' AND status = 'open'),
      'manual_value', NULL, 120e9, 'x', 'https://example.com/x')$$);
SET ROLE app_owner;
SELECT gov.resolve_conflict((SELECT conflict_id FROM gov.source_conflict WHERE record_key->>'issuer_id' = '2' AND status = 'open'),
       'manual_value', NULL, 120e9, 'Theo BCTC kiểm toán', 'https://example.com/abc-fy2023.pdf') \g /dev/null
SELECT t.ok('app_owner: conflict resolved, record written with provenance',
  (SELECT string_agg(li.code || ':' || v.source_id, ' ' ORDER BY li.code) FROM fin.financial_statement s JOIN fin.statement_value v USING (statement_id)
   JOIN fin.line_item li USING (line_item_id) WHERE s.issuer_id = 2 AND s.fiscal_year = 2023 AND s.source_id = 'manual')
  = 'BS.TOTAL_ASSETS:finlens IS.REVENUE:manual');
SET ROLE app_reader;
SELECT t.ok('app_reader: point-in-time and valuation functions readable',
  (SELECT count(*) FROM mart.statement_value_asof('2026-12-01')) > 0 AND (SELECT count(*) FROM mart.valuation_on('2026-12-07')) > 0);
RESET ROLE;

-- ===================== 4. Giá, sự kiện, định giá =====================
INSERT INTO mkt.shares_outstanding (instrument_id, effective_date, source_id, outstanding_shares) VALUES
  (1, '2024-01-01', 'widata', 6396250000), (1, '2026-06-20', 'widata', 7035875000);
INSERT INTO mkt.price_eod (instrument_id, trade_date, source_id, close) VALUES
  (1, '2026-06-12', 'widata', 26500), (1, '2026-06-15', 'widata', 24200), (1, '2026-08-19', 'widata', 27000),
  (1, '2026-08-20', 'widata', 26500), (1, '2026-10-20', 'widata', 28000), (1, '2026-12-07', 'widata', 30010),
  (1, '2026-12-07', 'finlens', 30000);
INSERT INTO mkt.corporate_action (instrument_id, action_type, status, ex_date, ratio_new, ratio_base, cash_per_share, source_id) VALUES
  (1, 'stock_dividend', 'completed', '2026-06-15', 10, 100, NULL, 'widata'),
  (1, 'cash_dividend', 'completed', '2026-08-20', NULL, NULL, 500, 'widata');
REFRESH MATERIALIZED VIEW mart.price_adjusted;
SELECT t.eq('Giá điều chỉnh trước hai sự kiện', (SELECT adj_close FROM mart.price_adjusted WHERE trade_date = '2026-06-12'),
            26500 * (100.0 / 110) * (26500.0 / 27000), 1e-9);
-- TTM after the 2025 restatement: Q4/2025 = 15,100 - 10,500 = 4,600; Q3/2026 NPAT from FinLens (5,000.0005), so TTM = 18,400.0005 billion
SELECT t.eq('P/E ngày 07/12/2026 (dùng BCTC 2025 đã điều chỉnh)', (SELECT pe FROM mart.valuation_on('2026-12-07') WHERE ticker = 'HPG'), 7035875000::numeric * 30000 / 18400.0005e9);
SELECT t.eq('P/B ngày 07/12/2026', (SELECT pb FROM mart.valuation_on('2026-12-07') WHERE ticker = 'HPG'), 7035875000::numeric * 30000 / 134000e9);
SELECT t.ok('P/B: BS.NCI from WiData, equity from FinLens, price from FinLens, sources shown',
  (SELECT value_sources->'BS.NCI' = '["widata"]' AND value_sources->'BS.EQUITY_TOTAL' = '["finlens", "widata"]'
          AND price_source = 'finlens' FROM mart.valuation_on('2026-12-07') WHERE ticker = 'HPG'));
SELECT t.ok('Valuation shows the share-count and dividend sources',
  (SELECT shares_source = 'widata' AND dividend_sources = '{widata}' FROM mart.valuation_on('2026-12-07') WHERE ticker = 'HPG'));
SELECT t.eq('Tỷ suất cổ tức 12 tháng', (SELECT dividend_yield FROM mart.valuation_on('2026-12-07') WHERE ticker = 'HPG'), 500.0 / 30000);
CALL mart.refresh_valuation('2026-12-01', '2026-12-07');
SELECT t.eq('Bảng định giá theo ngày được nạp', (SELECT count(*) FROM mart.valuation_daily WHERE instrument_id = 1), 5);
SELECT t.ok('Daily valuation table stores the sources',
  (SELECT price_source = 'finlens' AND shares_source = 'widata' AND value_sources->'BS.NCI' = '["widata"]'
   FROM mart.valuation_daily WHERE instrument_id = 1 AND as_of = '2026-12-07'));

-- ===================== 5. Danh mục cá nhân =====================
INSERT INTO pf.account (account_id, broker_id, account_label, account_type) OVERRIDING SYSTEM VALUE VALUES (1, 5, 'Tài khoản chính', 'cash');
INSERT INTO pf.trade (account_id, instrument_id, trade_date, side, quantity, price, fee, tax, external_ref) VALUES
  (1, 1, '2026-03-02', 'buy', 1000, 20000, 30000, 0, 'SK-001'),
  (1, 1, '2026-05-04', 'buy', 1000, 26000, 39000, 0, 'SK-002'),
  (1, 1, '2026-10-20', 'sell', 1500, 30000, 45000, 45000, 'SK-003');
INSERT INTO pf.position_adjustment (account_id, instrument_id, effective_date, quantity_change, reason, external_ref)
VALUES (1, 1, '2026-06-20', 200, 'stock_dividend', 'CT-2026-06');
WITH x AS (INSERT INTO pf.trade (account_id, instrument_id, trade_date, side, quantity, price, external_ref)
           VALUES (1, 1, '2026-03-02', 'buy', 1000, 20000, 'SK-001') ON CONFLICT (account_id, external_ref) DO NOTHING RETURNING 1)
SELECT t.eq('Nhập lại giao dịch cùng mã sao kê không tạo bản trùng', (SELECT count(*) FROM x), 0);
SELECT t.eq('BQGQ: số lượng còn lại', (SELECT quantity FROM mart.cost_basis('2026-12-07', 'avg')), 700);
SELECT t.eq('BQGQ: lãi đã thực hiện', (SELECT realized_pnl FROM mart.cost_basis('2026-12-07', 'avg')), 44910000 - 46069000::numeric * 1500 / 2200, 1e-12);
SELECT t.eq('FIFO: giá vốn còn lại', (SELECT cost_total FROM mart.cost_basis('2026-12-07', 'fifo')), 13019500);
SELECT t.eq('FIFO: lãi đã thực hiện', (SELECT realized_pnl FROM mart.cost_basis('2026-12-07', 'fifo')), 11860500);
SELECT t.eq('Giá trị thị trường vị thế', (SELECT market_value FROM mart.portfolio_position('2026-12-07')), 700 * 30000);

-- BCTC mẫu cho phần 7 (hạn công bố); chèn trước khi chạy quy tắc chất lượng
INSERT INTO fin.financial_statement (issuer_id, fiscal_year, fiscal_period, period_end, scope, period_basis, audit_status, template, source_id) VALUES
  (1, 2014, 'Q3', '2014-09-30', 'consolidated', 'ytd', 'unaudited', 'corporate', 'widata'),
  (1, 2019, 'FY', '2019-12-31', 'consolidated', 'ytd', 'audited',   'corporate', 'widata'),
  (1, 2020, 'FY', '2020-12-31', 'separate',     'ytd', 'audited',   'corporate', 'widata'),
  (1, 2024, 'Q1', '2024-03-31', 'separate',     'ytd', 'unaudited', 'corporate', 'widata'),
  (1, 2024, 'Q3', '2024-09-30', 'consolidated', 'ytd', 'reviewed',  'corporate', 'widata'),
  (1, 2024, 'H1', '2024-06-30', 'consolidated', 'ytd', 'reviewed',  'corporate', 'widata'),
  (1, 2010, 'FY', '2010-12-31', 'consolidated', 'ytd', 'audited',   'corporate', 'widata');
CREATE FUNCTION t.avail(p_year int, p_period text) RETURNS date LANGUAGE sql AS $$
  SELECT available_from FROM mart.statement_availability WHERE issuer_id = 1 AND fiscal_year = p_year AND fiscal_period = p_period $$;
-- ===================== 6. Chất lượng dữ liệu =====================
INSERT INTO mkt.price_eod (instrument_id, trade_date, source_id, close) VALUES (2, '2026-12-03', 'widata', 10000), (2, '2026-12-04', 'widata', 13000);
SELECT * FROM gov.run_dq('2026-12-07') \g /dev/null
SELECT t.ok('Phát hiện biến động giá bất thường (ABC +30%)', EXISTS (SELECT 1 FROM gov.dq_result WHERE rule_code = 'PRICE_JUMP' AND (record_key->>'instrument_id')::int = 2));
SELECT t.ok('Biến động có sự kiện doanh nghiệp không bị gắn cờ', NOT EXISTS (SELECT 1 FROM gov.dq_result WHERE rule_code = 'PRICE_JUMP' AND (record_key->>'instrument_id')::int = 1 AND record_key->>'trade_date' = '2026-06-15'));
SELECT t.ok('Phát hiện BCTC lệch cân đối (Q3/2026 lệch 1.000 tỷ)', EXISTS (SELECT 1 FROM gov.dq_result WHERE rule_code = 'BS_BALANCE'));
SELECT t.ok('Phát hiện mã đang niêm yết thiếu giá phiên gần nhất', EXISTS (SELECT 1 FROM gov.dq_result WHERE rule_code = 'PRICE_STALE'));
SELECT t.ok('Chỉ số xung đột mở = 0 sau khi giải quyết', (SELECT failed FROM gov.dq_metric WHERE rule_code = 'CONFLICT_OPEN') = 0);
SELECT t.ok('Sửa dữ liệu lõi được ghi nhật ký', (SELECT count(*) FROM gov.change_log) > 0);


-- ===================== 7. Hạn công bố theo văn bản pháp luật =====================
SELECT t.ok('TT52: BCTC quý hợp nhất Q3/2014 → +45 ngày', t.avail(2014,'Q3') = '2014-11-14'::date);
SELECT t.ok('TT155: BCTC năm hợp nhất 2019 → +100 ngày (gia hạn tối đa)', t.avail(2019,'FY') = '2020-04-09'::date);
SELECT t.ok('TT155 vẫn áp dụng cho BCTC năm 2020 (riêng lẻ, +90)', t.avail(2020,'FY') = '2021-03-31'::date);
SELECT t.ok('TT96: BCTC quý riêng lẻ Q1/2024 → +20 ngày', t.avail(2024,'Q1') = '2024-04-20'::date);
SELECT t.ok('TT96: BCTC quý đã soát xét Q3/2024 → +45 ngày', t.avail(2024,'Q3') = '2024-11-14'::date);
SELECT t.ok('TT96: BCTC bán niên hợp nhất H1/2024 → +60 ngày', t.avail(2024,'H1') = '2024-08-29'::date);
SELECT t.ok('Kỳ trước 01/06/2012 không có hạn → không dùng được đúng thời điểm', t.avail(2010,'FY') IS NULL);
SELECT t.ok('Quy tắc STMT_NO_AVAIL đếm BCTC 2010', (SELECT max(failed) FROM gov.dq_metric WHERE rule_code = 'STMT_NO_AVAIL') >= 1);
-- No source gives the audit status: stored as unknown; the latest applicable deadline applies (reviewed quarter, +45)
SELECT stg.insert_statement('{"issuer_id":2,"fiscal_year":2026,"fiscal_period":"Q3","scope":"consolidated","period_end":"2026-09-30",
  "period_basis":"discrete","template":"corporate","values":{}}'::jsonb || jsonb_build_object('values',
  jsonb_build_object((SELECT line_item_id FROM fin.line_item WHERE code = 'IS.REVENUE')::text, 1000e9)), 'finlens', NULL, NULL) \g /dev/null
SELECT t.ok('Audit status from no source: stored as unknown, no field source',
  (SELECT audit_status = 'unknown' AND NOT field_source ? 'audit_status' FROM fin.financial_statement WHERE issuer_id = 2 AND fiscal_year = 2026));
SELECT t.ok('Audit status unknown, no WiData version: latest applicable deadline (TT96 reviewed quarter, 30/9 + 45 = 14/11/2026)',
  (SELECT available_from = '2026-11-14' AND available_basis = 'deadline' FROM mart.statement_availability WHERE issuer_id = 2 AND fiscal_year = 2026));
SELECT t.ok('Mã MIC HOSE = XSTC, UPCoM = XHNX', (SELECT mic FROM ref.exchange WHERE exchange_code='HOSE') = 'XSTC' AND (SELECT mic FROM ref.exchange WHERE exchange_code='UPCOM') = 'XHNX');

-- ===================== 8. Performance: availability dates at scale =====================
-- 6,000 periods: 4,000 with WiData version 1 in the core and a FinLens version 1; 2,000 with WiData only in staging
-- (rejected) and a FinLens version 1. 10,000 statements, one value each.
INSERT INTO ref.organization (organization_id, legal_name, short_name, org_type) OVERRIDING SYSTEM VALUE
SELECT 100000 + i, 'Perf ' || i, 'P' || i, 'corporate' FROM generate_series(1, 6000) i;
INSERT INTO fin.financial_statement (issuer_id, fiscal_year, fiscal_period, period_end, scope, period_basis, audit_status, template, source_id, published_date)
SELECT 100000 + i, 2025, 'Q1', date '2025-03-31', 'consolidated', 'discrete', 'unaudited', 'corporate', 'widata', date '2025-04-20' FROM generate_series(1, 4000) i
UNION ALL
SELECT 100000 + i, 2025, 'Q1', date '2025-03-31', 'consolidated', 'discrete', 'unknown', 'corporate', 'finlens', NULL::date FROM generate_series(1, 6000) i;
INSERT INTO fin.statement_value (statement_id, line_item_id, value, source_id)
SELECT s.statement_id, (SELECT line_item_id FROM fin.line_item WHERE code = 'IS.REVENUE'), 1e9, s.source_id
FROM fin.financial_statement s WHERE s.issuer_id > 100000;
INSERT INTO stg.staging_record (source_id, dataset, record_key, payload, status)
SELECT 'widata', 'financial_statement', jsonb_build_object('issuer_id', 100000 + i, 'fiscal_year', 2025, 'fiscal_period', 'Q1', 'scope', 'consolidated'),
       jsonb_build_object('published_date', '2025-04-22', 'audit_status', 'unaudited', 'values', '{}'::jsonb), 'rejected'
FROM generate_series(1, 6000) i;
ANALYZE fin.financial_statement; ANALYZE fin.statement_value; ANALYZE stg.staging_record;
CREATE TEMP TABLE perf AS SELECT clock_timestamp() AS t0;
CREATE TEMP TABLE perf_n AS SELECT count(*) AS n, count(*) FILTER (WHERE available_basis = 'widata_original' AND available_from = '2025-04-22') AS staged
FROM mart.statement_availability WHERE issuer_id > 100000;
SELECT t.ok('10,000 statements: availability dates (WiData original from core or staging) in under 3 seconds',
  (SELECT n = 10000 AND staged = 2000 FROM perf_n) AND clock_timestamp() - (SELECT t0 FROM perf) < interval '3 seconds');
UPDATE perf SET t0 = clock_timestamp();
CREATE TEMP TABLE perf_v AS SELECT count(*) AS n FROM mart.statement_value_asof('2026-12-01') WHERE issuer_id > 100000;
SELECT t.ok('10,000 statements: per-value point-in-time read in under 3 seconds',
  (SELECT n = 6000 FROM perf_v) AND clock_timestamp() - (SELECT t0 FROM perf) < interval '3 seconds');

SELECT format('%s %2s. %s%s', CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, n, name, CASE WHEN ok THEN '' ELSE ' — ' || detail END) FROM t.result ORDER BY n;
SELECT format('TỔNG: %s/%s đạt', count(*) FILTER (WHERE ok), count(*)) FROM t.result;
ROLLBACK;
