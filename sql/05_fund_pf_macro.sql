-- =====================================================================
-- 05 QUỸ (fund), DANH MỤC CÁ NHÂN (pf), VĨ MÔ (macro)
-- =====================================================================

-- ---------- Quỹ ----------
CREATE TABLE fund.fund_nav (
  fund_id            bigint NOT NULL REFERENCES ref.fund_terms,
  nav_date           date NOT NULL,
  source_id          text NOT NULL REFERENCES gov.source,
  nav_per_unit       numeric NOT NULL CHECK (nav_per_unit > 0),
  total_nav          numeric CHECK (total_nav >= 0),
  units_outstanding  numeric CHECK (units_outstanding >= 0),
  batch_id           bigint REFERENCES gov.load_batch,
  PRIMARY KEY (fund_id, nav_date, source_id)
);

CREATE TABLE fund.fund_holding (
  fund_id            bigint NOT NULL REFERENCES ref.fund_terms,
  report_date        date NOT NULL,
  line_no            integer NOT NULL CHECK (line_no > 0),
  source_id          text NOT NULL REFERENCES gov.source,
  held_instrument_id bigint REFERENCES ref.instrument,   -- trống nếu tài sản không có trong database
  holding_name       text NOT NULL,
  asset_class        text NOT NULL CHECK (asset_class IN ('equity','bond','fund','cash','deposit','derivative','other')),
  quantity           numeric,
  market_value       numeric,
  weight             numeric CHECK (weight >= -1 AND weight <= 1),
  batch_id           bigint REFERENCES gov.load_batch,
  PRIMARY KEY (fund_id, report_date, line_no, source_id)
);
CREATE INDEX fund_holding_held_idx ON fund.fund_holding (held_instrument_id, report_date DESC);

-- ---------- Danh mục cá nhân ----------
CREATE TABLE pf.account (
  account_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  broker_id      bigint NOT NULL REFERENCES ref.organization,
  account_label  text NOT NULL,                     -- tên gợi nhớ; không lưu số tài khoản đầy đủ
  account_type   text NOT NULL CHECK (account_type IN ('cash','margin','derivative')),
  currency_code  char(3) NOT NULL DEFAULT 'VND' REFERENCES ref.currency,
  opened_on      date,
  closed_on      date,
  UNIQUE (broker_id, account_label),
  CHECK (closed_on IS NULL OR opened_on IS NULL OR closed_on >= opened_on)
);

CREATE TABLE pf.trade (
  trade_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  account_id      bigint NOT NULL REFERENCES pf.account,
  instrument_id   bigint NOT NULL REFERENCES ref.instrument,
  trade_date      date NOT NULL,
  settlement_date date,
  side            text NOT NULL CHECK (side IN ('buy','sell','open_long','close_long','open_short','close_short')),
  quantity        numeric NOT NULL CHECK (quantity > 0),
  price           numeric NOT NULL CHECK (price > 0),
  fee             numeric NOT NULL DEFAULT 0 CHECK (fee >= 0),
  tax             numeric NOT NULL DEFAULT 0 CHECK (tax >= 0),
  external_ref    text NOT NULL,                    -- mã trên sao kê: nhập lại không tạo bản trùng
  note            text,
  entered_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (account_id, external_ref),
  CHECK (settlement_date IS NULL OR settlement_date >= trade_date)
);
CREATE INDEX trade_account_idx ON pf.trade (account_id, instrument_id, trade_date);

CREATE TABLE pf.cash_movement (
  movement_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  account_id     bigint NOT NULL REFERENCES pf.account,
  value_date     date NOT NULL,
  movement_type  text NOT NULL CHECK (movement_type IN ('deposit','withdrawal','dividend','fee','tax','interest',
                   'margin_loan','margin_repayment','margin_deposit','margin_release','variation_margin','other')),
  amount         numeric NOT NULL,                  -- dương = tiền vào tài khoản
  instrument_id  bigint REFERENCES ref.instrument,
  external_ref   text NOT NULL,
  note           text,
  UNIQUE (account_id, external_ref)
);

CREATE TABLE pf.position_adjustment (
  adjustment_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  account_id      bigint NOT NULL REFERENCES pf.account,
  instrument_id   bigint NOT NULL REFERENCES ref.instrument,
  effective_date  date NOT NULL,
  quantity_change numeric NOT NULL CHECK (quantity_change <> 0),
  cost_change     numeric NOT NULL DEFAULT 0,       -- vd tiền mua quyền phát hành thêm
  reason          text NOT NULL CHECK (reason IN ('stock_dividend','bonus_share','rights_subscription','split','transfer_in','transfer_out','other')),
  action_id       bigint REFERENCES mkt.corporate_action,
  external_ref    text NOT NULL,
  UNIQUE (account_id, external_ref)
);

-- ---------- Vĩ mô ----------
CREATE TABLE macro.series (
  series_code  text PRIMARY KEY CHECK (series_code ~ '^[A-Z0-9_.]+$'),  -- vd VN.CPI.YOY
  name_vi      text NOT NULL,
  category     text NOT NULL CHECK (category IN ('macro','commodity','yield','fx','rate')),
  unit         text NOT NULL,
  frequency    text NOT NULL CHECK (frequency IN ('daily','weekly','monthly','quarterly','yearly')),
  geo          char(2) NOT NULL DEFAULT 'VN' REFERENCES ref.country
);

CREATE TABLE macro.observation (
  series_code    text NOT NULL REFERENCES macro.series,
  obs_date       date NOT NULL,
  source_id      text NOT NULL REFERENCES gov.source,
  version_no     smallint NOT NULL DEFAULT 1,
  value          numeric NOT NULL,
  published_date date,
  known_at       timestamptz NOT NULL DEFAULT now(),
  superseded_at  timestamptz,
  batch_id       bigint REFERENCES gov.load_batch,
  PRIMARY KEY (series_code, obs_date, source_id, version_no)
);
CREATE UNIQUE INDEX observation_current_uq ON macro.observation (series_code, obs_date, source_id) WHERE superseded_at IS NULL;

SELECT gov.attach_change_log(t) FROM unnest(ARRAY[
  'fund.fund_nav','fund.fund_holding','pf.account','pf.trade','pf.cash_movement','pf.position_adjustment',
  'macro.series','macro.observation'
]::regclass[]) t;
