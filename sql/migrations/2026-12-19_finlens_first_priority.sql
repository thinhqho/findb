-- =====================================================================
-- Source priority FinLens-first for an existing database (FDB-TASK-2, FDB-ADR-9)
-- Order: manual 0, finlens 1, widata 2. A new database gets this order from
-- sql/01_gov.sql and sql/08_seed_dq.sql; this script aligns one built earlier.
-- Idempotent: running it again changes nothing. Applying it to the RDS
-- database requires Thinh's approval.
-- =====================================================================
BEGIN;

-- analysis_priority is UNIQUE and not deferrable: move the rows that change to
-- negative values first, then to their targets.
UPDATE gov.source s SET analysis_priority = -1 - t.priority
FROM (VALUES ('manual', 0), ('finlens', 1), ('widata', 2)) AS t(source_id, priority)
WHERE s.source_id = t.source_id AND s.analysis_priority <> t.priority;

UPDATE gov.source SET analysis_priority = -1 - analysis_priority
WHERE analysis_priority < 0;

UPDATE gov.data_contract
SET spec = jsonb_set(spec, '{source_priority}', '["manual", "finlens", "widata"]')
WHERE contract_id = 'valuation-core'
  AND spec->'source_priority' IS DISTINCT FROM '["manual", "finlens", "widata"]'::jsonb;

-- Data catalogue in English (FDB-ADR-16); COMMENT ON simply replaces the text.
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
COMMENT ON COLUMN fin.financial_statement.published_date IS 'Date the market knew (date the company published)';
COMMENT ON COLUMN fin.financial_statement.known_at IS 'Time the system received the figures';

COMMIT;
