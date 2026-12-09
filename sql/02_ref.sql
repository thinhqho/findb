-- =====================================================================
-- 02 THAM CHIẾU, ĐỊNH DANH, CÔNG CỤ (ref)
-- =====================================================================

CREATE TABLE ref.country (
  country_code  char(2) PRIMARY KEY CHECK (country_code ~ '^[A-Z]{2}$'),   -- ISO 3166-1 alpha-2
  name          text NOT NULL
);

CREATE TABLE ref.currency (
  currency_code char(3) PRIMARY KEY CHECK (currency_code ~ '^[A-Z]{3}$'),  -- ISO 4217
  name          text NOT NULL
);

CREATE TABLE ref.exchange (
  exchange_code text PRIMARY KEY,                 -- HOSE, HNX, UPCOM, HNX_DER, HNX_BOND
  mic           char(4) UNIQUE,                   -- ISO 10383
  name          text NOT NULL,
  country_code  char(2) NOT NULL REFERENCES ref.country,
  timezone      text NOT NULL DEFAULT 'Asia/Ho_Chi_Minh'
);

CREATE TABLE ref.trading_calendar (
  exchange_code  text NOT NULL REFERENCES ref.exchange,
  cal_date       date NOT NULL,
  is_trading_day boolean NOT NULL,
  note           text,
  PRIMARY KEY (exchange_code, cal_date)
);

CREATE TABLE ref.industry (
  industry_id  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  scheme       text NOT NULL DEFAULT 'ICB',
  code         text NOT NULL,
  level        smallint NOT NULL CHECK (level BETWEEN 1 AND 4),
  name_vi      text NOT NULL,
  name_en      text,
  parent_id    integer REFERENCES ref.industry,
  UNIQUE (scheme, code)
);

-- Pháp nhân: tổ chức phát hành (kể cả chưa niêm yết), CTCK, công ty quản lý quỹ, kiểm toán
CREATE TABLE ref.organization (
  organization_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  legal_name      text NOT NULL,
  short_name      text,
  legal_name_en   text,
  org_type        text NOT NULL CHECK (org_type IN ('corporate','bank','securities','insurance','fund_manager','auditor','government','other')),
  tax_code        text UNIQUE CHECK (tax_code ~ '^[0-9]{10}(-[0-9]{3})?$'),
  country_code    char(2) NOT NULL DEFAULT 'VN' REFERENCES ref.country,
  fiscal_year_end_month smallint NOT NULL DEFAULT 12 CHECK (fiscal_year_end_month BETWEEN 1 AND 12),
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ref.organization_industry (
  organization_id bigint NOT NULL REFERENCES ref.organization,
  industry_id     integer NOT NULL REFERENCES ref.industry,
  valid_from      date NOT NULL,
  valid_to        date,
  source_id       text NOT NULL REFERENCES gov.source,
  valid           daterange GENERATED ALWAYS AS (daterange(valid_from, valid_to, '[)')) STORED,
  PRIMARY KEY (organization_id, valid_from, source_id),
  CHECK (valid_to IS NULL OR valid_to > valid_from),
  EXCLUDE USING gist (organization_id WITH =, source_id WITH =, valid WITH &&)
);

CREATE TABLE ref.person (
  person_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  full_name  text NOT NULL,
  note       text
);

-- Công cụ tài chính (mọi loại); điều khoản riêng nằm ở bảng *_terms
CREATE TABLE ref.instrument (
  instrument_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  instrument_type text NOT NULL CHECK (instrument_type IN ('equity','fund','warrant','bond','future')),
  issuer_id       bigint REFERENCES ref.organization,   -- quỹ: công ty quản lý nằm ở fund_terms
  name            text NOT NULL,
  isin            text UNIQUE CHECK (ref.isin_is_valid(isin)),
  currency_code   char(3) NOT NULL DEFAULT 'VND' REFERENCES ref.currency,
  created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX instrument_issuer_idx ON ref.instrument (issuer_id);

CREATE TABLE ref.equity_terms (
  instrument_id bigint PRIMARY KEY REFERENCES ref.instrument,
  par_value     numeric NOT NULL DEFAULT 10000 CHECK (par_value > 0),
  share_class   text NOT NULL DEFAULT 'common' CHECK (share_class IN ('common','preferred'))
);

CREATE TABLE ref.market_index (
  index_id      integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code          text NOT NULL UNIQUE,             -- VNINDEX, VN30, HNX30
  name          text NOT NULL,
  exchange_code text REFERENCES ref.exchange,
  base_date     date,
  base_value    numeric
);

CREATE TABLE ref.fund_terms (
  instrument_id      bigint PRIMARY KEY REFERENCES ref.instrument,
  fund_type          text NOT NULL CHECK (fund_type IN ('etf','open_end','closed_end')),
  manager_id         bigint NOT NULL REFERENCES ref.organization,
  benchmark_index_id integer REFERENCES ref.market_index,
  management_fee     numeric CHECK (management_fee >= 0),   -- phân số/năm
  inception_date     date
);

CREATE TABLE ref.warrant_terms (
  instrument_id    bigint PRIMARY KEY REFERENCES ref.instrument,
  underlying_id    bigint NOT NULL REFERENCES ref.instrument,
  option_type      text NOT NULL CHECK (option_type IN ('call','put')),
  exercise_price   numeric NOT NULL CHECK (exercise_price > 0),
  conversion_ratio numeric NOT NULL CHECK (conversion_ratio > 0),  -- số chứng quyền cho 1 cổ phiếu
  issue_date       date,
  maturity_date    date NOT NULL,
  settlement_type  text NOT NULL DEFAULT 'cash' CHECK (settlement_type IN ('cash','physical')),
  CHECK (issue_date IS NULL OR maturity_date > issue_date)
);

CREATE TABLE ref.bond_terms (
  instrument_id    bigint PRIMARY KEY REFERENCES ref.instrument,
  face_value       numeric NOT NULL CHECK (face_value > 0),
  issue_date       date NOT NULL,
  maturity_date    date NOT NULL,
  coupon_type      text NOT NULL CHECK (coupon_type IN ('fixed','floating','zero','mixed')),
  coupon_rate      numeric CHECK (coupon_rate >= 0),   -- phân số/năm, kỳ đầu với lãi thả nổi
  coupons_per_year smallint CHECK (coupons_per_year IN (0,1,2,4,12)),
  offering_type    text NOT NULL CHECK (offering_type IN ('public','private')),
  secured          boolean,
  callable         boolean NOT NULL DEFAULT false,
  issue_size       numeric CHECK (issue_size > 0),     -- tổng mệnh giá phát hành, VND
  CHECK (maturity_date > issue_date)
);

CREATE TABLE ref.bond_cashflow (
  instrument_id   bigint NOT NULL REFERENCES ref.bond_terms,
  payment_date    date NOT NULL,
  flow_type       text NOT NULL CHECK (flow_type IN ('interest','principal')),
  amount_per_unit numeric CHECK (amount_per_unit >= 0),
  rate            numeric,
  source_id       text NOT NULL REFERENCES gov.source,
  PRIMARY KEY (instrument_id, payment_date, flow_type, source_id)
);

CREATE TABLE ref.future_terms (
  instrument_id       bigint PRIMARY KEY REFERENCES ref.instrument,
  underlying_index_id integer NOT NULL REFERENCES ref.market_index,
  multiplier          numeric NOT NULL CHECK (multiplier > 0),
  contract_month      date NOT NULL CHECK (extract(day FROM contract_month) = 1),
  last_trading_date   date NOT NULL
);

-- Niêm yết theo thời gian: đổi mã, chuyển sàn tạo dòng mới; công cụ giữ nguyên
CREATE TABLE ref.listing (
  listing_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  instrument_id  bigint NOT NULL REFERENCES ref.instrument,
  exchange_code  text NOT NULL REFERENCES ref.exchange,
  ticker         text NOT NULL CHECK (ticker ~ '^[A-Z0-9]+$'),
  valid_from     date NOT NULL,
  valid_to       date,                             -- trống = đang niêm yết
  is_primary     boolean NOT NULL DEFAULT true,
  end_reason     text CHECK (end_reason IN ('exchange_transfer','ticker_change','delisted','matured','merged','other')),
  valid          daterange GENERATED ALWAYS AS (daterange(valid_from, valid_to, '[)')) STORED,
  CHECK (valid_to IS NULL OR valid_to > valid_from),
  CHECK ((valid_to IS NULL) = (end_reason IS NULL)),
  -- một ticker trên một sàn chỉ thuộc một công cụ tại một thời điểm
  EXCLUDE USING gist (exchange_code WITH =, ticker WITH =, valid WITH &&),
  -- một công cụ chỉ có một niêm yết chính tại một thời điểm
  EXCLUDE USING gist (instrument_id WITH =, valid WITH &&) WHERE (is_primary)
);
CREATE INDEX listing_ticker_idx ON ref.listing (ticker, valid_from DESC);

CREATE TABLE ref.index_constituent (
  index_id      integer NOT NULL REFERENCES ref.market_index,
  instrument_id bigint NOT NULL REFERENCES ref.instrument,
  valid_from    date NOT NULL,
  valid_to      date,
  weight_cap    numeric CHECK (weight_cap > 0 AND weight_cap <= 1),
  free_float    numeric CHECK (free_float > 0 AND free_float <= 1),
  source_id     text NOT NULL REFERENCES gov.source,
  valid         daterange GENERATED ALWAYS AS (daterange(valid_from, valid_to, '[)')) STORED,
  PRIMARY KEY (index_id, instrument_id, valid_from, source_id),
  EXCLUDE USING gist (index_id WITH =, instrument_id WITH =, source_id WITH =, valid WITH &&)
);

SELECT gov.attach_change_log(t) FROM unnest(ARRAY[
  'ref.organization','ref.organization_industry','ref.instrument','ref.equity_terms','ref.fund_terms',
  'ref.warrant_terms','ref.bond_terms','ref.bond_cashflow','ref.future_terms','ref.listing','ref.index_constituent'
]::regclass[]) t;

INSERT INTO ref.country VALUES ('VN','Việt Nam'), ('US','Hoa Kỳ');
INSERT INTO ref.currency VALUES ('VND','Đồng Việt Nam'), ('USD','Đô la Mỹ');
