# Database tài chính Việt Nam — mô hình vật lý (PostgreSQL)

Hiện thực bước 3 trong quy trình khái niệm → logic → vật lý của *Financial Data Engineering* (Khraisha, 2024).

## Cài đặt
```
createdb findb
for f in sql/0*.sql; do psql -d findb -v ON_ERROR_STOP=1 -f "$f"; done
psql -d findb -f tests/test_physical.sql      # 97 checks, rolled back automatically
```
Yêu cầu PostgreSQL 16 trở lên (đã chạy thử trên 16). Extension duy nhất: `btree_gist` (có sẵn trên RDS).

## Các file
| File | Nội dung |
|---|---|
| `00_foundation.sql` | extension, 9 schema, hàm kiểm tra ISIN |
| `01_gov.sql` | nguồn, lô nạp, mục lục vùng thô, ánh xạ mã, ngưỡng, vùng kiểm tra, xung đột, cảnh báo, data contract, quy tắc chất lượng, nhật ký thay đổi |
| `02_ref.sql` | quốc gia, tiền tệ, sàn, lịch, ngành ICB, tổ chức, cá nhân, công cụ + điều khoản theo loại, niêm yết theo thời gian, chỉ số |
| `03_fin.sql` | danh mục chỉ tiêu, hạn công bố, BCTC có phiên bản, giá trị chỉ tiêu, thuyết minh riêng, kiểm toán, báo cáo CTCK, kế hoạch, chỉ số của nguồn |
| `04_mkt.sql` | giá cuối ngày (phân vùng theo năm), phái sinh, trái phiếu, giao dịch theo nhóm nhà đầu tư, chỉ số, cổ phiếu lưu hành, room ngoại, sự kiện doanh nghiệp, sự kiện trái phiếu, cổ đông lớn, giao dịch nội bộ |
| `05_fund_pf_macro.sql` | NAV, danh mục quỹ; tài khoản, giao dịch, biến động tiền, điều chỉnh vị thế; chuỗi và quan sát vĩ mô |
| `06_promotion.sql` | đưa dữ liệu từ vùng kiểm tra vào lõi, phát hiện xung đột, rút về cách ly, giải quyết xung đột |
| `07_mart.sql` | lớp phân tích: tập công cụ tại ngày, giá trị ưu tiên, BCTC đúng thời điểm, quý rời rạc, TTM, giá điều chỉnh, định giá theo ngày, giá vốn BQGQ và FIFO |
| `08_seed_dq.sql` | sàn, hạn công bố, chỉ tiêu dùng chung, data contract, quy tắc chất lượng và hàm chạy, data catalogue (English `COMMENT ON`) |
| `09_roles.sql` | vai trò app_reader, app_loader, app_owner và phân quyền |

## Quy trình nạp (cho bước sau)
1. Ghi tệp gốc lên S3 (`raw/<nguồn>/<tập dữ liệu>/<yyyy>/<mm>/<dd>/`), ghi `gov.load_batch` và `gov.raw_record`.
2. Chuẩn hoá về mã nội bộ (qua `gov.source_identifier`), ghi vào `stg.staging_record` trạng thái `pending`.
3. Gọi `stg.promote('<tập dữ liệu>')` hoặc `stg.promote_statements()`.
4. Xem `gov.alert` và `gov.source_conflict`; giải quyết bằng `gov.resolve_conflict(...)`.
5. `REFRESH MATERIALIZED VIEW CONCURRENTLY mart.price_adjusted; CALL mart.refresh_valuation(từ, đến); SELECT * FROM gov.run_dq();`

## Hạ tầng AWS

Thư mục `infra/` chứa mã Terraform tạo database, mạng, S3, mật khẩu và cảnh báo ở vùng Singapore. Thư mục `scripts/` chứa các script mở đường hầm, cài schema, mở psql và sao lưu. Hướng dẫn từng bước nằm trong `infra/README.md`.

## Documentation

Documents (decisions, specifications, task cards, reviews, agent roster) live in Notion, the source of truth: https://app.notion.com/p/4311903346d68163b096f6130b20b157. Rules for agents working in this repository are in `CLAUDE.md` and `.claude/agents/`.
