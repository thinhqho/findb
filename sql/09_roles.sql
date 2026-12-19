-- =====================================================================
-- 09 VAI TRÒ VÀ PHÂN QUYỀN (tạo người dùng đăng nhập riêng rồi GRANT vai trò tương ứng)
-- =====================================================================
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_reader') THEN CREATE ROLE app_reader NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_loader') THEN CREATE ROLE app_loader NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_owner')  THEN CREATE ROLE app_owner  NOLOGIN; END IF;
END $$;

-- Đọc: mọi schema (trợ lý AI, công cụ phân tích)
GRANT USAGE ON SCHEMA gov, stg, ref, fin, mkt, fund, pf, macro, mart TO app_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA gov, stg, ref, fin, mkt, fund, pf, macro, mart TO app_reader;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA mart TO app_reader;

-- Nạp dữ liệu: ghi vùng thô, vùng kiểm tra, tham chiếu; đưa dữ liệu vào lõi qua hàm
GRANT app_reader TO app_loader;
GRANT INSERT, UPDATE ON gov.load_batch, gov.raw_record, gov.source_identifier, stg.staging_record TO app_loader;
GRANT INSERT, UPDATE ON ALL TABLES IN SCHEMA ref, fin, mkt, fund, macro TO app_loader;
GRANT INSERT ON gov.source_conflict, gov.alert, gov.change_log, gov.dq_result, gov.dq_metric TO app_loader;
GRANT UPDATE ON gov.source_conflict TO app_loader;
GRANT DELETE ON ALL TABLES IN SCHEMA mkt, fin, fund TO app_loader;          -- chỉ dùng khi rút về khu cách ly
GRANT INSERT, DELETE ON mart.valuation_daily TO app_loader;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA stg, gov TO app_loader;
GRANT EXECUTE ON ALL PROCEDURES IN SCHEMA mart TO app_loader;
-- Provenance of resolved statements (other sources, 'manual') is written only through conflict resolution (FDB-ADR-42)
REVOKE EXECUTE ON FUNCTION stg.insert_resolved_statement(jsonb, text, bigint, bigint) FROM PUBLIC, app_reader, app_loader;

-- Chủ dữ liệu: giải quyết xung đột, sửa danh mục chỉ tiêu, nhập danh mục cá nhân, chỉnh ngưỡng
GRANT app_loader TO app_owner;
GRANT EXECUTE ON FUNCTION stg.insert_resolved_statement(jsonb, text, bigint, bigint) TO app_owner;
GRANT INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA pf TO app_owner;
GRANT INSERT, UPDATE ON gov.tolerance_rule, gov.dq_rule, gov.data_contract, gov.alert, fin.line_item, fin.disclosure_deadline TO app_owner;

-- Không ai được sửa hay xoá nhật ký thay đổi
REVOKE UPDATE, DELETE ON gov.change_log FROM PUBLIC, app_reader, app_loader, app_owner;

-- Bảng và hàm tạo sau này (phân vùng mới, bảng mới) tự nhận quyền tương ứng
ALTER DEFAULT PRIVILEGES IN SCHEMA gov, stg, ref, fin, mkt, fund, pf, macro, mart GRANT SELECT ON TABLES TO app_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA mart GRANT EXECUTE ON FUNCTIONS TO app_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA ref, fin, mkt, fund, macro GRANT INSERT, UPDATE ON TABLES TO app_loader;
ALTER DEFAULT PRIVILEGES IN SCHEMA pf GRANT INSERT, UPDATE, DELETE ON TABLES TO app_owner;
