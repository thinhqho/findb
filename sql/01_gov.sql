-- =====================================================================
-- 01 QUẢN TRỊ DỮ LIỆU (gov) và VÙNG KIỂM TRA (stg)
-- =====================================================================

-- Nguồn: thứ tự ưu tiên khi phân tích (nhỏ hơn = ưu tiên hơn): manual 0, widata 1, finlens 2
CREATE TABLE gov.source (
  source_id          text PRIMARY KEY CHECK (source_id ~ '^[a-z_]+$'),
  name               text NOT NULL,
  analysis_priority  smallint NOT NULL UNIQUE,
  active             boolean NOT NULL DEFAULT true
);

-- Một lần nạp một tập dữ liệu từ một nguồn
CREATE TABLE gov.load_batch (
  batch_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  source_id    text NOT NULL REFERENCES gov.source,
  dataset      text NOT NULL,                       -- vd 'price_eod', 'financial_statement'
  started_at   timestamptz NOT NULL DEFAULT now(),
  finished_at  timestamptz,
  status       text NOT NULL DEFAULT 'running' CHECK (status IN ('running','succeeded','failed')),
  row_count    integer,
  note         text
);

-- Vùng thô: bản ghi nguyên văn nằm trên S3; bảng này là mục lục trỏ tới từng bản ghi
CREATE TABLE gov.raw_record (
  raw_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  batch_id      bigint NOT NULL REFERENCES gov.load_batch,
  object_key    text NOT NULL,                      -- s3://<bucket>/raw/<source>/<dataset>/<yyyy>/<mm>/<dd>/<batch>.<ext>
  record_locator text NOT NULL DEFAULT '',          -- vị trí trong tệp (số dòng, JSON path)
  sha256        char(64) NOT NULL,                  -- băm nội dung để phát hiện trùng và sửa đổi
  received_at   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (object_key, record_locator)
);

-- Ánh xạ mã của nguồn -> mã nội bộ, có thời hạn (đối chiếu thực thể)
CREATE TABLE gov.source_identifier (
  entity_type   text NOT NULL CHECK (entity_type IN ('organization','instrument','listing','index','series','person')),
  source_id     text NOT NULL REFERENCES gov.source,
  source_key    text NOT NULL,                      -- vd 'HPG', 'VN30F1M', mã nội bộ của nguồn
  valid_from    date NOT NULL DEFAULT '1900-01-01',
  valid_to      date,
  entity_id     bigint NOT NULL,
  match_method  text NOT NULL CHECK (match_method IN ('standard_code','ticker_exchange','name','manual')),
  confidence    numeric(4,3) NOT NULL DEFAULT 1 CHECK (confidence BETWEEN 0 AND 1),
  verified_at   timestamptz,
  valid         daterange GENERATED ALWAYS AS (daterange(valid_from, valid_to, '[)')) STORED,
  PRIMARY KEY (entity_type, source_id, source_key, valid_from),
  EXCLUDE USING gist (entity_type WITH =, source_id WITH =, source_key WITH =, valid WITH &&)
);
CREATE INDEX source_identifier_entity_idx ON gov.source_identifier (entity_type, entity_id);

-- Ngưỡng sai số làm tròn theo tập dữ liệu và trường; lệch <= max(abs_tol, rel_tol*|giá trị|) coi là khớp
CREATE TABLE gov.tolerance_rule (
  dataset   text NOT NULL,
  field     text NOT NULL,                          -- '*' = mọi trường số của tập dữ liệu
  abs_tol   numeric NOT NULL DEFAULT 0 CHECK (abs_tol >= 0),
  rel_tol   numeric NOT NULL DEFAULT 0 CHECK (rel_tol >= 0),
  note      text,
  PRIMARY KEY (dataset, field)
);

CREATE OR REPLACE FUNCTION gov.within_tolerance(p_dataset text, p_field text, a numeric, b numeric)
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT CASE
    WHEN a IS NULL OR b IS NULL THEN a IS NOT DISTINCT FROM b
    ELSE abs(a - b) <= COALESCE(
      (SELECT GREATEST(t.abs_tol, t.rel_tol * GREATEST(abs(a), abs(b)))
       FROM gov.tolerance_rule t
       WHERE t.dataset = p_dataset AND t.field IN (p_field, '*')
       ORDER BY (t.field = p_field) DESC LIMIT 1), 0)
  END
$$;

-- Vùng kiểm tra và khu cách ly: bản ghi đã chuẩn hoá (tên, đơn vị, mã nội bộ) chờ đối chiếu
CREATE TABLE stg.staging_record (
  staging_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  batch_id     bigint REFERENCES gov.load_batch,
  source_id    text NOT NULL REFERENCES gov.source,
  dataset      text NOT NULL,
  record_key   jsonb NOT NULL,                      -- khoá tự nhiên, vd {"instrument_id":1,"trade_date":"2026-12-08"}
  payload      jsonb NOT NULL,                      -- các trường đã chuẩn hoá
  raw_id       bigint REFERENCES gov.raw_record,
  status       text NOT NULL DEFAULT 'pending'
               CHECK (status IN ('pending','promoted','quarantined','rejected','superseded')),
  status_reason text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX staging_record_open_idx ON stg.staging_record (dataset, status) WHERE status IN ('pending','quarantined');
CREATE INDEX staging_record_key_idx ON stg.staging_record USING gin (record_key);

-- Xung đột giữa nguồn và cách giải quyết
CREATE TABLE gov.source_conflict (
  conflict_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  dataset         text NOT NULL,
  record_key      jsonb NOT NULL,
  field           text NOT NULL,
  values_by_source jsonb NOT NULL,                  -- {"widata": 30000, "finlens": 30500}
  detected_at     timestamptz NOT NULL DEFAULT now(),
  status          text NOT NULL DEFAULT 'open' CHECK (status IN ('open','resolved')),
  resolution      text CHECK (resolution IN ('chose_source','manual_value')),
  chosen_source   text REFERENCES gov.source,
  resolved_value  numeric,
  reason          text,
  evidence_url    text,
  resolved_at     timestamptz,
  finalized       boolean NOT NULL DEFAULT false,      -- kết quả đã được ghi vào lõi
  -- đóng xung đột bắt buộc có cách giải quyết, lý do và bằng chứng
  CHECK (status = 'open' OR (resolution IS NOT NULL AND reason IS NOT NULL AND evidence_url IS NOT NULL AND resolved_at IS NOT NULL)),
  CHECK (resolution IS DISTINCT FROM 'chose_source' OR chosen_source IS NOT NULL),
  CHECK (resolution IS DISTINCT FROM 'manual_value' OR resolved_value IS NOT NULL)
);
CREATE UNIQUE INDEX source_conflict_open_uq ON gov.source_conflict (dataset, record_key, field) WHERE status = 'open';

-- Cảnh báo cho người dùng (xung đột, quy tắc chất lượng nghiêm trọng, nạp lỗi)
CREATE TABLE gov.alert (
  alert_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  alert_type   text NOT NULL CHECK (alert_type IN ('source_conflict','dq_fail','load_failed')),
  ref_id       bigint,
  message      text NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  acknowledged_at timestamptz
);

-- Data contract, quy tắc chất lượng, kết quả và chỉ số đo
CREATE TABLE gov.data_contract (
  contract_id  text PRIMARY KEY,
  title        text NOT NULL,
  spec         jsonb NOT NULL,                      -- trường, SLA, ngưỡng, giới hạn sử dụng
  version      text NOT NULL,
  valid_from   date NOT NULL DEFAULT current_date
);

CREATE TABLE gov.dq_rule (
  rule_code    text PRIMARY KEY,
  dimension    text NOT NULL CHECK (dimension IN ('errors','outliers','biases','granularity','duplicates',
                                                   'completeness','timeliness','constraints','relevance')),
  dataset      text NOT NULL,
  description  text NOT NULL,
  severity     text NOT NULL CHECK (severity IN ('info','warn','critical')),
  tolerance    numeric,                             -- ngưỡng tỷ lệ cho chỉ số đo (vd 0.005)
  contract_id  text REFERENCES gov.data_contract,
  active       boolean NOT NULL DEFAULT true
);

CREATE TABLE gov.dq_result (
  result_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  rule_code    text NOT NULL REFERENCES gov.dq_rule,
  batch_id     bigint REFERENCES gov.load_batch,
  record_key   jsonb NOT NULL,
  detail       jsonb NOT NULL DEFAULT '{}',
  flagged_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX dq_result_rule_idx ON gov.dq_result (rule_code, flagged_at DESC);

CREATE TABLE gov.dq_metric (
  rule_code    text NOT NULL REFERENCES gov.dq_rule,
  measured_at  timestamptz NOT NULL DEFAULT now(),
  checked      bigint NOT NULL,
  failed       bigint NOT NULL,
  ratio        numeric GENERATED ALWAYS AS (CASE WHEN checked > 0 THEN failed::numeric / checked END) STORED,
  status       text NOT NULL CHECK (status IN ('pass','warn','fail')),
  PRIMARY KEY (rule_code, measured_at)
);

-- Nhật ký thay đổi (audit trail): mọi sửa, xoá, rút về cách ly trên bảng lõi
CREATE TABLE gov.change_log (
  change_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  table_name   text NOT NULL,
  operation    text NOT NULL CHECK (operation IN ('UPDATE','DELETE','WITHDRAW')),
  old_row      jsonb,
  new_row      jsonb,
  actor        text NOT NULL,
  reason       text,
  changed_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX change_log_table_idx ON gov.change_log (table_name, changed_at DESC);

-- Trigger dùng chung: ghi UPDATE/DELETE vào change_log. Quy trình có thể đặt
--   SET LOCAL app.actor = 'loader:finlens'; SET LOCAL app.reason = '...'; SET LOCAL app.operation = 'WITHDRAW';
CREATE OR REPLACE FUNCTION gov.log_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO gov.change_log (table_name, operation, old_row, new_row, actor, reason)
  VALUES (TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME,
          COALESCE(NULLIF(current_setting('app.operation', true), ''), TG_OP),
          to_jsonb(OLD),
          CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(NEW) END,
          COALESCE(NULLIF(current_setting('app.actor', true), ''), session_user),
          NULLIF(current_setting('app.reason', true), ''));
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;

-- Gắn trigger cho một bảng lõi (gọi ở cuối mỗi file DDL)
CREATE OR REPLACE FUNCTION gov.attach_change_log(p_table regclass) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format('CREATE TRIGGER change_log AFTER UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE FUNCTION gov.log_change()', p_table);
END $$;

INSERT INTO gov.source (source_id, name, analysis_priority) VALUES
  ('manual',  'Nhập tay (giải quyết xung đột, danh mục cá nhân)', 0),
  ('widata',  'WiData', 1),
  ('finlens', 'FinLens', 2);
