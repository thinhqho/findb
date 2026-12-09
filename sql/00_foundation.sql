-- =====================================================================
-- 00 NỀN TẢNG: extension, schema, hàm kiểm tra dùng chung
-- PostgreSQL 16+ (RDS for PostgreSQL). Chỉ dùng tính năng chuẩn của PostgreSQL.
-- =====================================================================
CREATE EXTENSION IF NOT EXISTS btree_gist;   -- ràng buộc loại trừ kết hợp "=" và "&&" (khoảng thời gian)

CREATE SCHEMA IF NOT EXISTS gov;    -- quản trị: nguồn, lô nạp, ánh xạ mã, xung đột, chất lượng, nhật ký
CREATE SCHEMA IF NOT EXISTS stg;    -- vùng kiểm tra và khu cách ly
CREATE SCHEMA IF NOT EXISTS ref;    -- tham chiếu và định danh, công cụ và điều khoản
CREATE SCHEMA IF NOT EXISTS fin;    -- báo cáo tài chính, phân tích từ bên ngoài
CREATE SCHEMA IF NOT EXISTS mkt;    -- thị trường và sự kiện
CREATE SCHEMA IF NOT EXISTS fund;   -- quỹ: NAV, danh mục nắm giữ
CREATE SCHEMA IF NOT EXISTS pf;     -- danh mục cá nhân
CREATE SCHEMA IF NOT EXISTS macro;  -- vĩ mô, hàng hoá, lợi suất
CREATE SCHEMA IF NOT EXISTS mart;   -- lớp phân tích (dẫn xuất, dựng lại được)

-- ISIN (ISO 6166): 2 chữ cái quốc gia + 9 ký tự + 1 chữ số kiểm tra (Luhn trên dãy đã đổi chữ thành số)
CREATE OR REPLACE FUNCTION ref.isin_is_valid(p text) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE digits text := ''; ch char; i int; d int; s int := 0; dbl boolean := true;
BEGIN
  IF p !~ '^[A-Z]{2}[A-Z0-9]{9}[0-9]$' THEN RETURN false; END IF;
  FOR i IN 1..11 LOOP
    ch := substr(p, i, 1);
    digits := digits || CASE WHEN ch ~ '[0-9]' THEN ch ELSE (ascii(ch) - 55)::text END;
  END LOOP;
  FOR i IN REVERSE length(digits)..1 LOOP
    d := substr(digits, i, 1)::int;
    IF dbl THEN d := d * 2; IF d > 9 THEN d := d - 9; END IF; END IF;
    s := s + d; dbl := NOT dbl;
  END LOOP;
  RETURN (10 - s % 10) % 10 = substr(p, 12, 1)::int;
END $$;
