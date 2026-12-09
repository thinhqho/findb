-- =====================================================================
-- 04 THỊ TRƯỜNG VÀ SỰ KIỆN (mkt)
-- Bảng theo ngày lớn được phân vùng theo năm (truy vấn hay lọc theo khoảng ngày)
-- =====================================================================

CREATE TABLE mkt.price_eod (
  instrument_id      bigint NOT NULL REFERENCES ref.instrument,
  trade_date         date NOT NULL,
  source_id          text NOT NULL REFERENCES gov.source,
  open               numeric CHECK (open > 0),
  high               numeric CHECK (high > 0),
  low                numeric CHECK (low > 0),
  close              numeric NOT NULL CHECK (close > 0),   -- chưa điều chỉnh
  reference_price    numeric CHECK (reference_price > 0),
  ceiling_price      numeric CHECK (ceiling_price > 0),
  floor_price        numeric CHECK (floor_price > 0),
  average_price      numeric CHECK (average_price > 0),
  volume             bigint CHECK (volume >= 0),           -- khớp lệnh + thoả thuận
  traded_value       numeric CHECK (traded_value >= 0),
  volume_matched     bigint CHECK (volume_matched >= 0),
  value_matched      numeric CHECK (value_matched >= 0),
  volume_negotiated  bigint CHECK (volume_negotiated >= 0),
  value_negotiated   numeric CHECK (value_negotiated >= 0),
  batch_id           bigint REFERENCES gov.load_batch,
  raw_id             bigint,
  CHECK (low IS NULL OR high IS NULL OR low <= high),
  PRIMARY KEY (instrument_id, trade_date, source_id)
) PARTITION BY RANGE (trade_date);

CREATE TABLE mkt.future_eod (
  instrument_id     bigint NOT NULL,
  trade_date        date NOT NULL,
  source_id         text NOT NULL,
  settlement_price  numeric CHECK (settlement_price > 0),
  open_interest     bigint CHECK (open_interest >= 0),
  PRIMARY KEY (instrument_id, trade_date, source_id),
  FOREIGN KEY (instrument_id, trade_date, source_id) REFERENCES mkt.price_eod
);

CREATE TABLE mkt.bond_eod (
  instrument_id      bigint NOT NULL,
  trade_date         date NOT NULL,
  source_id          text NOT NULL,
  yield_to_maturity  numeric,                       -- phân số/năm
  accrued_interest   numeric CHECK (accrued_interest >= 0),
  PRIMARY KEY (instrument_id, trade_date, source_id),
  FOREIGN KEY (instrument_id, trade_date, source_id) REFERENCES mkt.price_eod
);

CREATE TABLE mkt.investor_flow_eod (
  instrument_id  bigint NOT NULL REFERENCES ref.instrument,
  trade_date     date NOT NULL,
  investor_group text NOT NULL CHECK (investor_group IN ('foreign','proprietary','domestic_individual','domestic_institution','foreign_individual','foreign_institution')),
  channel        text NOT NULL CHECK (channel IN ('matched','negotiated','total')),
  source_id      text NOT NULL REFERENCES gov.source,
  buy_volume     bigint CHECK (buy_volume >= 0),
  sell_volume    bigint CHECK (sell_volume >= 0),
  buy_value      numeric CHECK (buy_value >= 0),
  sell_value     numeric CHECK (sell_value >= 0),
  batch_id       bigint REFERENCES gov.load_batch,
  PRIMARY KEY (instrument_id, trade_date, investor_group, channel, source_id)
) PARTITION BY RANGE (trade_date);

CREATE TABLE mkt.index_eod (
  index_id      integer NOT NULL REFERENCES ref.market_index,
  trade_date    date NOT NULL,
  source_id     text NOT NULL REFERENCES gov.source,
  open          numeric CHECK (open > 0),
  high          numeric CHECK (high > 0),
  low           numeric CHECK (low > 0),
  close         numeric NOT NULL CHECK (close > 0),
  volume        bigint CHECK (volume >= 0),
  traded_value  numeric CHECK (traded_value >= 0),
  batch_id      bigint REFERENCES gov.load_batch,
  CHECK (low IS NULL OR high IS NULL OR low <= high),
  PRIMARY KEY (index_id, trade_date, source_id)
);

-- Phân vùng theo năm 2000–2040 và phân vùng mặc định
DO $$
DECLARE y int;
BEGIN
  FOR y IN 2000..2040 LOOP
    EXECUTE format('CREATE TABLE mkt.price_eod_%s PARTITION OF mkt.price_eod FOR VALUES FROM (%L) TO (%L)',
                   y, make_date(y,1,1), make_date(y+1,1,1));
    EXECUTE format('CREATE TABLE mkt.investor_flow_eod_%s PARTITION OF mkt.investor_flow_eod FOR VALUES FROM (%L) TO (%L)',
                   y, make_date(y,1,1), make_date(y+1,1,1));
  END LOOP;
END $$;
CREATE TABLE mkt.price_eod_default PARTITION OF mkt.price_eod DEFAULT;
CREATE TABLE mkt.investor_flow_eod_default PARTITION OF mkt.investor_flow_eod DEFAULT;
-- Mặt cắt theo ngày: BRIN nhỏ, hợp với dữ liệu nạp theo thứ tự ngày
CREATE INDEX price_eod_date_brin ON mkt.price_eod USING brin (trade_date);
CREATE INDEX investor_flow_eod_date_brin ON mkt.investor_flow_eod USING brin (trade_date);

CREATE TABLE mkt.shares_outstanding (
  instrument_id      bigint NOT NULL REFERENCES ref.instrument,
  effective_date     date NOT NULL,
  source_id          text NOT NULL REFERENCES gov.source,
  outstanding_shares bigint CHECK (outstanding_shares >= 0),
  listed_shares      bigint CHECK (listed_shares >= 0),
  treasury_shares    bigint CHECK (treasury_shares >= 0),
  batch_id           bigint REFERENCES gov.load_batch,
  PRIMARY KEY (instrument_id, effective_date, source_id)
);

CREATE TABLE mkt.foreign_ownership (
  instrument_id   bigint NOT NULL REFERENCES ref.instrument,
  as_of           date NOT NULL,
  source_id       text NOT NULL REFERENCES gov.source,
  holding_shares  bigint CHECK (holding_shares >= 0),
  limit_ratio     numeric CHECK (limit_ratio >= 0 AND limit_ratio <= 1),
  batch_id        bigint REFERENCES gov.load_batch,
  PRIMARY KEY (instrument_id, as_of, source_id)
);

CREATE TABLE mkt.corporate_action (
  action_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  instrument_id    bigint NOT NULL REFERENCES ref.instrument,
  action_type      text NOT NULL CHECK (action_type IN ('cash_dividend','stock_dividend','bonus_share','rights_issue',
                     'private_placement','esop','split','reverse_split','treasury_buyback','conversion','merger')),
  status           text NOT NULL DEFAULT 'announced' CHECK (status IN ('announced','approved','completed','cancelled')),
  announce_date    date,
  ex_date          date,
  record_date      date,
  payment_date     date,
  cash_per_share   numeric CHECK (cash_per_share >= 0),       -- VND/cp
  ratio_new        numeric CHECK (ratio_new > 0),               -- cổ tức/thưởng: số cp nhận thêm; tách/gộp: tổng số cp sau
  ratio_base       numeric CHECK (ratio_base > 0),              -- ... cho mỗi ratio_base cp hiện có
  issue_price      numeric CHECK (issue_price >= 0),
  shares_issued    bigint CHECK (shares_issued >= 0),
  fiscal_year_ref  smallint,
  source_id        text NOT NULL REFERENCES gov.source,
  batch_id         bigint REFERENCES gov.load_batch,
  CHECK (payment_date IS NULL OR ex_date IS NULL OR payment_date >= ex_date),
  CHECK (record_date IS NULL OR ex_date IS NULL OR record_date >= ex_date),
  CHECK (action_type <> 'cash_dividend' OR cash_per_share IS NOT NULL),
  CHECK (action_type NOT IN ('stock_dividend','bonus_share','rights_issue','split','reverse_split')
         OR (ratio_new IS NOT NULL AND ratio_base IS NOT NULL))
);
CREATE UNIQUE INDEX corporate_action_uq ON mkt.corporate_action
  (instrument_id, action_type, COALESCE(ex_date, record_date, announce_date), source_id);
CREATE INDEX corporate_action_ex_idx ON mkt.corporate_action (instrument_id, ex_date);

CREATE TABLE mkt.bond_event (
  event_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  instrument_id  bigint NOT NULL REFERENCES ref.bond_terms,
  event_type     text NOT NULL CHECK (event_type IN ('late_interest','late_principal','extension','early_redemption','default','restructuring','other')),
  event_date     date NOT NULL,
  amount         numeric,
  description    text,
  source_id      text NOT NULL REFERENCES gov.source,
  batch_id       bigint REFERENCES gov.load_batch
);
CREATE INDEX bond_event_instrument_idx ON mkt.bond_event (instrument_id, event_date DESC);

CREATE TABLE mkt.major_holding (
  holding_id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id    bigint NOT NULL REFERENCES ref.organization,     -- tổ chức bị sở hữu
  holder_org_id      bigint REFERENCES ref.organization,
  holder_person_id   bigint REFERENCES ref.person,
  as_of              date NOT NULL,
  shares             bigint CHECK (shares >= 0),
  ownership_ratio    numeric CHECK (ownership_ratio >= 0 AND ownership_ratio <= 1),
  source_id          text NOT NULL REFERENCES gov.source,
  batch_id           bigint REFERENCES gov.load_batch,
  CHECK (num_nonnulls(holder_org_id, holder_person_id) = 1)
);
CREATE UNIQUE INDEX major_holding_uq ON mkt.major_holding
  (organization_id, COALESCE(holder_org_id, -1), COALESCE(holder_person_id, -1), as_of, source_id);

CREATE TABLE mkt.insider_trade (
  trade_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  instrument_id   bigint NOT NULL REFERENCES ref.instrument,
  person_id       bigint REFERENCES ref.person,
  holder_org_id   bigint REFERENCES ref.organization,
  position        text,
  relationship    text,
  side            text NOT NULL CHECK (side IN ('buy','sell')),
  report_type     text NOT NULL CHECK (report_type IN ('registration','result')),
  shares_planned  bigint CHECK (shares_planned >= 0),
  shares_executed bigint CHECK (shares_executed >= 0),
  date_from       date,
  date_to         date,
  source_id       text NOT NULL REFERENCES gov.source,
  batch_id        bigint REFERENCES gov.load_batch,
  CHECK (num_nonnulls(person_id, holder_org_id) = 1),
  CHECK (date_to IS NULL OR date_from IS NULL OR date_to >= date_from)
);
CREATE INDEX insider_trade_instrument_idx ON mkt.insider_trade (instrument_id, date_to DESC);

SELECT gov.attach_change_log(t) FROM unnest(ARRAY[
  'mkt.price_eod','mkt.future_eod','mkt.bond_eod','mkt.investor_flow_eod','mkt.index_eod','mkt.shares_outstanding',
  'mkt.foreign_ownership','mkt.corporate_action','mkt.bond_event','mkt.major_holding','mkt.insider_trade'
]::regclass[]) t;
