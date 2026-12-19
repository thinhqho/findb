-- =====================================================================
-- 06 ĐƯA DỮ LIỆU TỪ VÙNG KIỂM TRA VÀO LÕI, XỬ LÝ XUNG ĐỘT NGUỒN
--   * Lệch trong ngưỡng (gov.tolerance_rule): ghi vào lõi, lưu song song theo nguồn.
--   * Lệch vượt ngưỡng: không ghi; bản ghi ở lại khu cách ly; tạo gov.source_conflict và gov.alert.
--   * Nguồn đến sau làm lệch: số của nguồn kia đang ở lõi bị rút về khu cách ly (change_log: WITHDRAW).
--   * gov.resolve_conflict(): chọn một nguồn hoặc nhập giá trị thứ ba; khi hết xung đột mở thì ghi vào lõi.
-- Hai loại tập dữ liệu:
--   - tập phẳng (một dòng lõi = một bản ghi): đăng ký trong gov.dataset_registry, xử lý chung;
--   - báo cáo tài chính (đầu báo cáo + nhiều giá trị chỉ tiêu): xử lý riêng.
-- =====================================================================

CREATE TABLE gov.dataset_registry (
  dataset     text PRIMARY KEY,
  core_table  regclass NOT NULL,
  key_cols    text[] NOT NULL,                     -- khoá tự nhiên, không gồm source_id
  value_cols  text[] NOT NULL                      -- các trường số được so giữa nguồn
);

INSERT INTO gov.dataset_registry VALUES
  ('price_eod',          'mkt.price_eod',          '{instrument_id,trade_date}',
     '{open,high,low,close,reference_price,volume,traded_value}'),
  ('index_eod',          'mkt.index_eod',          '{index_id,trade_date}',          '{open,high,low,close,volume,traded_value}'),
  ('shares_outstanding', 'mkt.shares_outstanding', '{instrument_id,effective_date}', '{outstanding_shares,listed_shares,treasury_shares}'),
  ('foreign_ownership',  'mkt.foreign_ownership',  '{instrument_id,as_of}',          '{holding_shares,limit_ratio}'),
  ('fund_nav',           'fund.fund_nav',          '{fund_id,nav_date}',             '{nav_per_unit,total_nav,units_outstanding}');

-- Ngưỡng mặc định (chỉnh theo trải nghiệm thực tế)
INSERT INTO gov.tolerance_rule VALUES
  ('price_eod', '*', 0, 0.0005, 'lệch tối đa 0,05% (làm tròn giá, đơn vị nghìn đồng)'),
  ('price_eod', 'volume', 0, 0.001, NULL),
  ('price_eod', 'traded_value', 0, 0.001, NULL),
  ('index_eod', '*', 0.01, 0, NULL),
  ('shares_outstanding', '*', 0, 0, 'số cổ phiếu phải khớp tuyệt đối'),
  ('foreign_ownership', '*', 0, 0.001, NULL),
  ('fund_nav', '*', 0, 0.0005, NULL),
  ('financial_statement', '*', 1000000, 0, 'BCTC: lệch tối đa 1 triệu đồng do làm tròn đơn vị');

-- ---------------------------------------------------------------------
-- Tiện ích
-- ---------------------------------------------------------------------
-- Điều kiện WHERE theo khoá tự nhiên lấy từ một jsonb
CREATE OR REPLACE FUNCTION gov.key_predicate(p_key_cols text[], p_alias text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT string_agg(format('%s.%I::text = ($1->>%L)', p_alias, c, c), ' AND ') FROM unnest(p_key_cols) c
$$;

CREATE OR REPLACE FUNCTION gov.raise_alert(p_type text, p_ref bigint, p_msg text) RETURNS void
LANGUAGE sql AS $$ INSERT INTO gov.alert (alert_type, ref_id, message) VALUES (p_type, p_ref, p_msg) $$;

-- Ghi/ghi đè một dòng vào bảng lõi phẳng từ jsonb (cột nào không có trong jsonb thì để trống)
CREATE OR REPLACE FUNCTION gov.upsert_core(p_table regclass, p_row jsonb) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE pk_name text; cols text; upd text;
BEGIN
  SELECT conname INTO pk_name FROM pg_constraint WHERE conrelid = p_table AND contype = 'p';
  SELECT string_agg(format('%I', attname), ', ' ORDER BY attnum),
         string_agg(format('%I = EXCLUDED.%I', attname, attname), ', ' ORDER BY attnum)
    INTO cols, upd
  FROM pg_attribute WHERE attrelid = p_table AND attnum > 0 AND NOT attisdropped AND attgenerated = '';
  EXECUTE format('INSERT INTO %s (%s) SELECT %s FROM jsonb_populate_record(NULL::%s, $1) '
                 'ON CONFLICT ON CONSTRAINT %I DO UPDATE SET %s', p_table, cols, cols, p_table, pk_name, upd)
    USING p_row;
END $$;

-- ---------------------------------------------------------------------
-- Tập phẳng
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION stg.promote(p_dataset text, p_batch_id bigint DEFAULT NULL)
RETURNS TABLE (promoted int, quarantined int) LANGUAGE plpgsql AS $$
DECLARE
  reg gov.dataset_registry; r stg.staging_record; o record; c text;
  a numeric; b numeric; n_prom int := 0; n_quar int := 0; conflicts jsonb; other_rows jsonb; v_conflict bigint;
BEGIN
  SELECT * INTO STRICT reg FROM gov.dataset_registry WHERE dataset = p_dataset;
  FOR r IN SELECT * FROM stg.staging_record
           WHERE dataset = p_dataset AND status = 'pending' AND (p_batch_id IS NULL OR batch_id = p_batch_id)
           ORDER BY staging_id FOR UPDATE LOOP
    conflicts := '[]'; other_rows := '[]';
    -- so với số của nguồn khác đang ở lõi
    FOR o IN EXECUTE format('SELECT to_jsonb(t) AS j FROM %s t WHERE %s AND t.source_id <> $2',
                            reg.core_table, gov.key_predicate(reg.key_cols, 't'))
             USING r.record_key, r.source_id LOOP
      FOREACH c IN ARRAY reg.value_cols LOOP
        a := (r.payload->>c)::numeric; b := (o.j->>c)::numeric;
        IF a IS NOT NULL AND b IS NOT NULL AND NOT gov.within_tolerance(p_dataset, c, a, b) THEN
          conflicts := conflicts || jsonb_build_object('field', c, 'other_source', o.j->>'source_id', 'mine', a, 'other', b);
          other_rows := other_rows || jsonb_build_array(o.j);
        END IF;
      END LOOP;
    END LOOP;
    -- đã có xung đột mở cho khoá này thì bản mới cũng vào khu cách ly
    IF jsonb_array_length(conflicts) = 0 AND EXISTS (
         SELECT 1 FROM gov.source_conflict WHERE dataset = p_dataset AND record_key = r.record_key AND status = 'open') THEN
      UPDATE gov.source_conflict SET values_by_source = values_by_source || jsonb_build_object(r.source_id, (r.payload->>field)::numeric)
       WHERE dataset = p_dataset AND record_key = r.record_key AND status = 'open';
      UPDATE stg.staging_record SET status = 'quarantined', status_reason = 'xung đột đang mở', updated_at = now()
       WHERE staging_id = r.staging_id;
      n_quar := n_quar + 1; CONTINUE;
    END IF;

    IF jsonb_array_length(conflicts) = 0 THEN
      PERFORM gov.upsert_core(reg.core_table, r.payload || r.record_key
              || jsonb_build_object('source_id', r.source_id, 'batch_id', r.batch_id, 'raw_id', r.raw_id));
      UPDATE stg.staging_record SET status = 'promoted', updated_at = now() WHERE staging_id = r.staging_id;
      n_prom := n_prom + 1;
    ELSE
      UPDATE stg.staging_record SET status = 'quarantined', status_reason = 'lệch vượt ngưỡng', updated_at = now()
       WHERE staging_id = r.staging_id;
      -- rút số của nguồn kia khỏi lõi về khu cách ly
      FOR o IN SELECT DISTINCT e AS j FROM jsonb_array_elements(other_rows) e LOOP
        INSERT INTO stg.staging_record (batch_id, source_id, dataset, record_key, payload, status, status_reason)
        VALUES ((o.j->>'batch_id')::bigint, o.j->>'source_id', p_dataset, r.record_key, o.j,
                'quarantined', 'rút khỏi lõi do nguồn ' || r.source_id || ' lệch');
        PERFORM set_config('app.operation', 'WITHDRAW', true);
        PERFORM set_config('app.reason', 'xung đột với nguồn ' || r.source_id, true);
        EXECUTE format('DELETE FROM %s t WHERE %s AND t.source_id = $2', reg.core_table, gov.key_predicate(reg.key_cols, 't'))
          USING r.record_key, o.j->>'source_id';
        PERFORM set_config('app.operation', '', true);
        PERFORM set_config('app.reason', '', true);
      END LOOP;
      FOR o IN SELECT e AS j FROM jsonb_array_elements(conflicts) e LOOP
        INSERT INTO gov.source_conflict (dataset, record_key, field, values_by_source)
        VALUES (p_dataset, r.record_key, o.j->>'field',
                jsonb_build_object(r.source_id, (o.j->>'mine')::numeric, o.j->>'other_source', (o.j->>'other')::numeric))
        ON CONFLICT (dataset, record_key, field) WHERE status = 'open'
        DO UPDATE SET values_by_source = gov.source_conflict.values_by_source || EXCLUDED.values_by_source
        RETURNING conflict_id INTO v_conflict;
        PERFORM gov.raise_alert('source_conflict', v_conflict,
                format('%s %s: trường %s lệch giữa nguồn (%s)', p_dataset, r.record_key, o.j->>'field', o.j));
      END LOOP;
      n_quar := n_quar + 1;
    END IF;
  END LOOP;
  RETURN QUERY SELECT n_prom, n_quar;
END $$;

-- Ghi vào lõi sau khi mọi xung đột của một khoá đã được giải quyết (tập phẳng)
CREATE OR REPLACE FUNCTION stg.finalize_flat(p_dataset text, p_key jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE reg gov.dataset_registry; base stg.staging_record; k record; final jsonb; chosen text; n_sources int; has_manual boolean;
BEGIN
  SELECT * INTO STRICT reg FROM gov.dataset_registry WHERE dataset = p_dataset;
  SELECT count(DISTINCT CASE WHEN resolution = 'chose_source' THEN chosen_source END),
         bool_or(resolution = 'manual_value'), max(chosen_source)
    INTO n_sources, has_manual, chosen
  FROM gov.source_conflict WHERE dataset = p_dataset AND record_key = p_key AND status = 'resolved' AND NOT finalized;
  IF NOT has_manual AND n_sources = 1 THEN
    -- mọi trường đều chọn cùng một nguồn: ghi nguyên bản ghi của nguồn đó
    SELECT * INTO base FROM stg.staging_record
     WHERE dataset = p_dataset AND record_key = p_key AND status = 'quarantined' AND source_id = chosen
     ORDER BY staging_id DESC LIMIT 1;
    final := base.payload || base.record_key || jsonb_build_object('source_id', base.source_id, 'batch_id', base.batch_id, 'raw_id', base.raw_id);
  ELSE
    -- giá trị tổng hợp ghi với nguồn 'manual': lấy bản của nguồn ưu tiên nhất, thay các trường đã quyết
    SELECT s.* INTO base FROM stg.staging_record s JOIN gov.source g USING (source_id)
     WHERE s.dataset = p_dataset AND s.record_key = p_key AND s.status = 'quarantined'
     ORDER BY g.analysis_priority, s.staging_id DESC LIMIT 1;
    final := base.payload || base.record_key;
    FOR k IN SELECT field, resolution, chosen_source, resolved_value, values_by_source FROM gov.source_conflict
             WHERE dataset = p_dataset AND record_key = p_key AND status = 'resolved' AND NOT finalized LOOP
      final := final || jsonb_build_object(k.field,
               CASE WHEN k.resolution = 'manual_value' THEN to_jsonb(k.resolved_value) ELSE k.values_by_source->k.chosen_source END);
    END LOOP;
    final := final || jsonb_build_object('source_id', 'manual', 'batch_id', NULL, 'raw_id', NULL);
  END IF;
  PERFORM gov.upsert_core(reg.core_table, final);
  UPDATE stg.staging_record SET status = CASE WHEN staging_id = base.staging_id AND final->>'source_id' <> 'manual'
                                              THEN 'promoted' ELSE 'rejected' END,
         status_reason = 'xung đột đã giải quyết', updated_at = now()
   WHERE dataset = p_dataset AND record_key = p_key AND status = 'quarantined';
END $$;

-- ---------------------------------------------------------------------
-- Báo cáo tài chính
-- payload: {issuer_id, fiscal_year, fiscal_period, scope, period_start, period_end, period_basis, template,
--           audit_status, published_date, values: {"<line_item_id>": value, ...}}
-- record_key: {issuer_id, fiscal_year, fiscal_period, scope}
-- ---------------------------------------------------------------------
-- Header fields of a statement that take the source priority per field (FDB-ADR-42)
CREATE OR REPLACE FUNCTION stg.statement_header_fields() RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT ARRAY['period_start','period_end','period_basis','template','audit_status','published_date']
$$;

-- Payload keys that only stg.statement_payload writes (a core version withdrawn to quarantine)
CREATE OR REPLACE FUNCTION stg.core_only_payload_keys() RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT ARRAY['version_no','known_at','from_restatement','field_sources','value_sources']
$$;

-- Supersedes the current version of the same source and period and returns the next version number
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

-- Writes a statement loaded from one source: every value and header field is recorded under p_source, whatever
-- the payload says; source 'manual' is written only by conflict resolution (stg.finalize_statement)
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

-- Writes a resolved statement with the provenance given in the payload (FDB-ADR-42): field_sources
-- {"<header field>": source}, value_sources {"<line_item_id>": source}; missing entries take p_source.
-- from_restatement marks a record holding values of a restated version (FDB-ADR-44). Called by
-- stg.finalize_statement; executable by app_owner only (sql/09_roles.sql).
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

-- Latest quarantined version of a statement from each source, with the source's priority
CREATE OR REPLACE FUNCTION stg.statement_candidates(p_key jsonb)
RETURNS TABLE (staging_id bigint, source_id text, pr smallint, payload jsonb) LANGUAGE sql STABLE AS $$
  SELECT DISTINCT ON (s.source_id) s.staging_id, s.source_id, g.analysis_priority, s.payload
  FROM stg.staging_record s JOIN gov.source g USING (source_id)
  WHERE s.dataset = 'financial_statement' AND s.record_key = p_key AND s.status = 'quarantined'
  ORDER BY s.source_id, s.staging_id DESC
$$;

-- Resolved statement, built per value (FDB-ADR-9, FDB-ADR-42): each header field except the published date and each
-- line item takes the resolved conflict value, else the value of the highest-priority quarantined version that has it. A flow line item
-- is taken only from a version with the resolved period basis, so year-to-date and discrete figures are not mixed.
-- The source of every value is recorded. If all values come from one source, the record keeps that source;
-- otherwise it is written with source 'manual'.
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

-- ---------------------------------------------------------------------
-- Giải quyết xung đột (người dùng gọi)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION gov.resolve_conflict(p_conflict_id bigint, p_resolution text, p_chosen_source text,
       p_resolved_value numeric, p_reason text, p_evidence_url text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c gov.source_conflict;
BEGIN
  UPDATE gov.source_conflict SET status = 'resolved', resolution = p_resolution, chosen_source = p_chosen_source,
         resolved_value = p_resolved_value, reason = p_reason, evidence_url = p_evidence_url, resolved_at = now()
   WHERE conflict_id = p_conflict_id AND status = 'open' RETURNING * INTO c;
  IF NOT FOUND THEN RAISE EXCEPTION 'Xung đột % không tồn tại hoặc đã đóng', p_conflict_id; END IF;
  IF EXISTS (SELECT 1 FROM gov.source_conflict WHERE dataset = c.dataset AND record_key = c.record_key AND status = 'open') THEN
    RETURN 'còn xung đột mở cho bản ghi này';
  END IF;
  IF c.dataset = 'financial_statement' THEN PERFORM stg.finalize_statement(c.record_key);
  ELSE PERFORM stg.finalize_flat(c.dataset, c.record_key); END IF;
  UPDATE gov.source_conflict SET finalized = true
   WHERE dataset = c.dataset AND record_key = c.record_key AND status = 'resolved' AND NOT finalized;
  RETURN 'đã ghi vào lõi';
END $$;
