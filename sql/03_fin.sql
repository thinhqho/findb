-- =====================================================================
-- 03 BÁO CÁO TÀI CHÍNH VÀ PHÂN TÍCH TỪ BÊN NGOÀI (fin)
-- =====================================================================

-- Danh mục chỉ tiêu (concept kiểu XBRL): toàn bộ chỉ tiêu các mẫu BCTC Việt Nam, kể cả thuyết minh chuẩn
CREATE TABLE fin.line_item (
  line_item_id  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code          text NOT NULL UNIQUE CHECK (code ~ '^[A-Z0-9_.]+$'),
  template      text NOT NULL CHECK (template IN ('common','corporate','bank','securities','insurance')),
  statement     text NOT NULL CHECK (statement IN ('BS','IS','CF','NOTE')),
  name_vi       text NOT NULL,
  name_en       text,
  vas_code      text,                              -- mã số trên mẫu BCTC
  parent_id     integer REFERENCES fin.line_item,
  is_subtotal   boolean NOT NULL DEFAULT false,    -- bằng tổng các chỉ tiêu con (dùng kiểm tra chất lượng)
  measure       text NOT NULL CHECK (measure IN ('stock','flow')),
  unit_type     text NOT NULL DEFAULT 'money' CHECK (unit_type IN ('money','shares','money_per_share','ratio','count')),
  sort_order    integer NOT NULL DEFAULT 0
);
CREATE INDEX line_item_parent_idx ON fin.line_item (parent_id);

-- Hạn công bố theo quy định, dùng khi thiếu ngày công bố
CREATE TABLE fin.disclosure_deadline (
  period_kind  text NOT NULL CHECK (period_kind IN ('quarter','half_year','year')),
  scope        text NOT NULL CHECK (scope IN ('consolidated','separate','parent')),
  reviewed     boolean NOT NULL DEFAULT false,   -- true: chỉ áp dụng cho BCTC đã soát xét
  days_after_period_end smallint NOT NULL CHECK (days_after_period_end > 0),
  valid_from   date NOT NULL,                     -- áp dụng cho kỳ có ngày kết thúc từ ngày này
  valid_to     date,
  legal_basis  text NOT NULL,
  note         text,
  PRIMARY KEY (period_kind, scope, reviewed, valid_from)
);

-- Một phiên bản của một bộ BCTC từ một nguồn
CREATE TABLE fin.financial_statement (
  statement_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  issuer_id      bigint NOT NULL REFERENCES ref.organization,
  fiscal_year    smallint NOT NULL CHECK (fiscal_year BETWEEN 1990 AND 2100),
  fiscal_period  text NOT NULL CHECK (fiscal_period IN ('Q1','Q2','Q3','Q4','H1','H2','FY')),
  period_start   date,
  period_end     date NOT NULL,
  scope          text NOT NULL CHECK (scope IN ('consolidated','separate','parent')),
  period_basis   text NOT NULL CHECK (period_basis IN ('discrete','ytd')),
  audit_status   text NOT NULL DEFAULT 'unknown' CHECK (audit_status IN ('unknown','unaudited','reviewed','audited')),  -- unknown: no source gives it
  template       text NOT NULL CHECK (template IN ('corporate','bank','securities','insurance')),
  currency_code  char(3) NOT NULL DEFAULT 'VND' REFERENCES ref.currency,
  source_id      text NOT NULL REFERENCES gov.source,
  version_no     smallint NOT NULL DEFAULT 1 CHECK (version_no >= 1),
  published_date date,                             -- thị trường biết
  known_at       timestamptz NOT NULL DEFAULT now(), -- hệ thống biết
  superseded_at  timestamptz,
  batch_id       bigint REFERENCES gov.load_batch,
  raw_id         bigint REFERENCES gov.raw_record,
  field_source   jsonb NOT NULL DEFAULT '{}',      -- source of each header field, e.g. {"published_date": "widata"} (FDB-ADR-42)
  from_restatement boolean NOT NULL DEFAULT false, -- resolved record holding values of a restated version (FDB-ADR-44)
  UNIQUE (issuer_id, fiscal_year, fiscal_period, scope, source_id, version_no),
  CHECK (period_start IS NULL OR period_end > period_start),
  CHECK (published_date IS NULL OR published_date >= period_end),
  CHECK (superseded_at IS NULL OR superseded_at >= known_at)
);
-- một phiên bản hiện hành mỗi (tổ chức, năm, kỳ, phạm vi, nguồn)
CREATE UNIQUE INDEX financial_statement_current_uq ON fin.financial_statement
  (issuer_id, fiscal_year, fiscal_period, scope, source_id) WHERE superseded_at IS NULL;
CREATE INDEX financial_statement_period_idx ON fin.financial_statement (period_end, scope) WHERE superseded_at IS NULL;

-- Giá trị chỉ tiêu (fact kiểu XBRL), dạng dài
CREATE TABLE fin.statement_value (
  statement_id  bigint NOT NULL REFERENCES fin.financial_statement ON DELETE CASCADE,
  line_item_id  integer NOT NULL REFERENCES fin.line_item,
  value         numeric NOT NULL,
  source_id     text NOT NULL REFERENCES gov.source,  -- source of this value; differs from the statement's in a resolved record (FDB-ADR-42)
  raw_id        bigint REFERENCES gov.raw_record,
  PRIMARY KEY (statement_id, line_item_id)
);
CREATE INDEX statement_value_item_idx ON fin.statement_value (line_item_id, statement_id);  -- mặt cắt một chỉ tiêu

-- Thuyết minh riêng từng doanh nghiệp: không chuẩn hoá, chỉ để tra cứu
CREATE TABLE fin.statement_note_item (
  statement_id   bigint NOT NULL REFERENCES fin.financial_statement ON DELETE CASCADE,
  note_section   text NOT NULL,                    -- mục thuyết minh, vd 'Vay và nợ thuê tài chính'
  line_no        integer NOT NULL CHECK (line_no > 0),
  period_label   text NOT NULL,                    -- 'cuối kỳ', 'đầu kỳ', 'luỹ kế'
  label_raw      text NOT NULL,                    -- tên dòng nguyên văn
  value          numeric,
  related_line_item_id integer REFERENCES fin.line_item,
  raw_id         bigint REFERENCES gov.raw_record,
  PRIMARY KEY (statement_id, note_section, line_no, period_label)
);
CREATE INDEX statement_note_item_label_idx ON fin.statement_note_item USING gin (to_tsvector('simple', label_raw));

CREATE TABLE fin.audit_opinion (
  statement_id  bigint PRIMARY KEY REFERENCES fin.financial_statement ON DELETE CASCADE,
  auditor_id    bigint REFERENCES ref.organization,
  opinion       text NOT NULL CHECK (opinion IN ('unqualified','qualified','adverse','disclaimer','emphasis_of_matter')),
  note          text
);

CREATE TABLE fin.analyst_report (
  report_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  issuer_id       bigint NOT NULL REFERENCES ref.organization,
  broker_id       bigint NOT NULL REFERENCES ref.organization,
  report_date     date NOT NULL,
  title           text NOT NULL DEFAULT '',
  recommendation  text CHECK (recommendation IN ('buy','outperform','hold','underperform','sell','not_rated')),
  target_price    numeric CHECK (target_price > 0),
  source_id       text NOT NULL REFERENCES gov.source,
  batch_id        bigint REFERENCES gov.load_batch,
  UNIQUE (issuer_id, broker_id, report_date, title, source_id)
);

CREATE TABLE fin.analyst_estimate (
  report_id     bigint NOT NULL REFERENCES fin.analyst_report ON DELETE CASCADE,
  fiscal_year   smallint NOT NULL,
  line_item_id  integer NOT NULL REFERENCES fin.line_item,
  value         numeric NOT NULL,
  PRIMARY KEY (report_id, fiscal_year, line_item_id)
);

CREATE TABLE fin.company_guidance (
  issuer_id      bigint NOT NULL REFERENCES ref.organization,
  fiscal_year    smallint NOT NULL,
  line_item_id   integer NOT NULL REFERENCES fin.line_item,
  source_id      text NOT NULL REFERENCES gov.source,
  value          numeric NOT NULL,
  approved_date  date,
  batch_id       bigint REFERENCES gov.load_batch,
  PRIMARY KEY (issuer_id, fiscal_year, line_item_id, source_id)
);

-- Chỉ số do nguồn tính ("hộp đen"): chỉ để đối chiếu, không dùng làm chỉ số chính
CREATE TABLE fin.vendor_metric (
  entity_type  text NOT NULL CHECK (entity_type IN ('instrument','organization','index')),
  entity_id    bigint NOT NULL,
  metric_code  text NOT NULL,
  basis        text NOT NULL CHECK (basis IN ('daily','quarter','ttm','fy')),
  as_of        date NOT NULL,
  source_id    text NOT NULL REFERENCES gov.source,
  value        numeric,
  batch_id     bigint REFERENCES gov.load_batch,
  PRIMARY KEY (entity_type, entity_id, metric_code, basis, as_of, source_id)
);

SELECT gov.attach_change_log(t) FROM unnest(ARRAY[
  'fin.line_item','fin.financial_statement','fin.statement_value','fin.statement_note_item','fin.audit_opinion',
  'fin.analyst_report','fin.analyst_estimate','fin.company_guidance'
]::regclass[]) t;
