# Hạ tầng AWS cho findb

Mã Terraform trong thư mục này tạo toàn bộ hạ tầng ở vùng Singapore (`ap-southeast-1`) bằng một lệnh, và xoá được cũng bằng một lệnh.

## Những gì sẽ được tạo

| Thành phần | Cấu hình |
| --- | --- |
| Mạng riêng (VPC) | 1 subnet công khai cho máy trung gian, 2 subnet riêng cho database (không ra internet) |
| Database | RDS PostgreSQL 16, `db.t4g.medium`, gp3 100 GB tự mở rộng tới 500 GB, mã hoá, bắt buộc TLS, sao lưu 14 ngày, bật chống xoá nhầm |
| Máy trung gian | EC2 `t4g.nano`, không mở cổng vào nào; laptop kết nối qua AWS Session Manager. Chạy `pg_dump` lên S3 mỗi sáng thứ Hai (03:00 giờ VN) |
| Lưu trữ S3 | `findb-raw-<mã tài khoản>`: dữ liệu thô, giữ vĩnh viễn, sau 90 ngày chuyển sang lớp rẻ hơn. `findb-backup-<mã tài khoản>`: bản `pg_dump`, giữ khoảng một năm |
| Mật khẩu | Tài khoản quản trị do AWS tự tạo và xoay vòng; 3 tài khoản `findb_loader`, `findb_owner`, `findb_reader` sinh ngẫu nhiên. Tất cả nằm trong Secrets Manager |
| Cảnh báo qua email | Ổ đĩa còn dưới 10 GB, CPU cao, tín dụng CPU sắp cạn, thiếu bộ nhớ; chi phí **của dự án** vượt 80% của 250 USD hoặc dự báo vượt 250 USD |
| Nhóm tài nguyên | `findb-resources` trong AWS Resource Groups: một trang liệt kê mọi tài nguyên của dự án |

## Đánh dấu tài nguyên của dự án

Tài khoản AWS này dùng chung cho nhiều việc, nên mọi tài nguyên của dự án được đánh dấu theo hai cách.

**1. Bộ nhãn giống nhau trên mọi tài nguyên** (Terraform tự gắn khi tạo):

| Nhãn | Giá trị | Ý nghĩa |
| --- | --- | --- |
| `Project` | `findb` | Dấu hiệu chính: lọc theo nhãn này để thấy toàn bộ tài nguyên và chi phí của dự án |
| `Environment` | `prod` | Môi trường |
| `Owner` | `Thinh` | Người chịu trách nhiệm |
| `ManagedBy` | `terraform` | Chỉ sửa qua Terraform, không sửa tay trong Console |
| `TerraformPath` | `findb/infra` | Mã quản lý tài nguyên này nằm ở đâu |
| `Purpose` | `Co so du lieu tai chinh Viet Nam` | Mục đích |

**2. Tiền tố tên `findb-`** trên mọi tài nguyên có tên: database `findb`, máy `findb-bastion`, bucket `findb-raw-…` và `findb-backup-…`, secret `findb/…`, cảnh báo `findb-…`, vai trò IAM `findb-bastion`, budget `findb-monthly`.

Muốn đổi tên dự án hoặc nhãn: sửa `project`, `owner`, `environment` trong `terraform.tfvars`, rồi chạy `terraform apply`. Tên mới và nhãn mới được áp lên mọi tài nguyên cùng lúc. Lưu ý: đổi `project` sẽ làm Terraform tạo lại các tài nguyên có tên cố định, trong đó có database. Vì vậy chỉ nên đổi trước khi có dữ liệu.

**Cách tìm tài nguyên của dự án**

- **Trong Console:** vào *Resource Groups & Tag Editor* → *Saved resource groups* → `findb-resources`. Hoặc vào *Tag Editor*, tìm theo nhãn `Project = findb` ở mọi vùng.
- **Bằng lệnh:** `./scripts/list_resources.sh` in ra danh sách Terraform đang quản lý và danh sách tài nguyên mang nhãn `Project=findb`. Nếu một tài nguyên chỉ có trong danh sách thứ hai, tức là nó được tạo thủ công bên ngoài Terraform.
- **Chi phí:** trong *Cost Explorer*, nhóm theo nhãn `Project` (sau khi bật nhãn phân bổ chi phí, xem bên dưới).

**Bật nhãn phân bổ chi phí (làm một lần, khoảng 1 ngày sau khi tạo hạ tầng).** AWS Billing chỉ nhận ra một nhãn sau khi đã thấy nó trên tài nguyên, thường trong vòng 24 giờ. Đến lúc đó, đặt `activate_cost_allocation_tag = true` trong `terraform.tfvars`, rồi chạy `terraform apply`. Cách khác là vào *Billing → Cost allocation tags*, chọn `Project` và bấm *Activate*. Budget `findb-monthly` chỉ tính chi phí mang nhãn `Project=findb`, nên trước khi bật nhãn, budget sẽ báo 0 USD. Nếu tài khoản thuộc một AWS Organization, việc bật nhãn phải làm ở tài khoản quản lý (management account).

**Những thứ không mang nhãn hoặc không tính vào chi phí theo nhãn.** Các thứ này vẫn thuộc dự án và bị xoá cùng khi chạy `terraform destroy`:

- card mạng (ENI) do RDS tự tạo trong VPC của dự án;
- danh sách kiểm soát mạng (NACL) mặc định của VPC dự án;
- một số khoản phí không gắn với tài nguyên cụ thể, như truyền dữ liệu, gọi API và thuế. Các khoản này không hiện trong lọc theo nhãn, nên tổng chi phí thực tế có thể cao hơn số trong budget vài USD.

**Quy tắc để về sau dễ thay đổi:** chỉ tạo và sửa tài nguyên của dự án qua Terraform. Nếu tiện tay sửa trong Console, lần `terraform apply` sau sẽ đưa nó về như mã. Nếu buộc phải tạo thủ công một tài nguyên cho dự án, hãy gắn nhãn `Project = findb` để `list_resources.sh` phát hiện ra.

## Chi phí ước tính mỗi tháng

| Hạng mục | USD |
| --- | --- |
| RDS `db.t4g.medium` (trả theo giờ) | khoảng 74 |
| Ổ đĩa gp3 100 GB | khoảng 12–14 (chưa có giá chính thức vùng Singapore) |
| Máy trung gian `t4g.nano` | khoảng 4 |
| Địa chỉ IPv4 công khai của máy trung gian | khoảng 3,7 (0,005 USD/giờ) |
| Secrets Manager (tối đa 4 secret) | khoảng 1,6 (0,40 USD/secret) |
| S3, sao lưu tự động, truyền dữ liệu | vài USD |
| **Tổng** | **khoảng 100** |

## Chuẩn bị (làm một lần)

1. **Tài khoản AWS.** Bật MFA cho tài khoản root, rồi tạo một người dùng quản trị riêng để làm việc hằng ngày (IAM Identity Center hoặc IAM user có quyền `AdministratorAccess`). Không dùng root để chạy Terraform.
2. **Cài phần mềm trên laptop** (macOS dùng Homebrew):
   ```bash
   brew install awscli terraform jq libpq
   brew link --force libpq            # để có lệnh psql
   brew install --cask session-manager-plugin
   ```
   Windows: cài AWS CLI v2, Terraform, jq, PostgreSQL client và Session Manager plugin từ trang chủ; chạy các script trong WSL hoặc Git Bash.
3. **Đăng nhập AWS CLI:** `aws configure sso` (nếu dùng Identity Center) hoặc `aws configure` (nếu dùng access key). Kiểm tra bằng `aws sts get-caller-identity`.

## Tạo hạ tầng

```bash
cd findb
./scripts/create_state_bucket.sh    # một lần: tạo bucket S3 lưu trạng thái Terraform, ghi infra/backend.hcl
cd infra
cp terraform.tfvars.example terraform.tfvars    # sửa alert_email; kiểm tra project, owner
terraform init -backend-config=backend.hcl
terraform plan        # xem trước danh sách tài nguyên sẽ tạo
terraform apply       # gõ yes; mất khoảng 15 phút, phần lâu nhất là database
```

Trạng thái Terraform nằm trong bucket `findb-tfstate-<mã tài khoản>` (có phiên bản, mã hoá, khoá chống chạy đồng thời), nên chạy được từ laptop hay từ AWS CloudShell đều như nhau. Bucket này tạo bằng script nên không do Terraform quản lý; nó cũng mang nhãn `Project=findb`.

Sau khi chạy xong, mở hộp thư và bấm **Confirm subscription** trong email của AWS SNS. Nếu không bấm, anh sẽ không nhận được cảnh báo.

## Cài database

Mở hai cửa sổ terminal tại thư mục `findb`:

```bash
# Cửa sổ 1: mở đường hầm, giữ cửa sổ này mở
./scripts/tunnel.sh

# Cửa sổ 2: cài schema, tạo 3 tài khoản, chạy bộ kiểm thử
./scripts/bootstrap_db.sh --test
```

Script chạy lại được nhiều lần: phần nào đã có thì bỏ qua. Kết quả đúng sẽ có dòng `TỔNG: 64/64 đạt`.

## Dùng hằng ngày

```bash
./scripts/tunnel.sh                 # cửa sổ 1
./scripts/psql.sh                   # cửa sổ 2: psql bằng tài khoản chỉ đọc
./scripts/psql.sh owner             # hoặc loader, admin
./scripts/dump_now.sh               # sao lưu ngay, ví dụ trước khi đổi cấu trúc
```

Công cụ đồ hoạ (DBeaver, TablePlus, DataGrip): khi đường hầm đang mở, kết nối tới `localhost:5433`, database `findb`, SSL `require`. Tên đăng nhập và mật khẩu lấy trong Secrets Manager (secret `findb/reader`, `findb/owner`, `findb/loader`).

## Thay đổi về sau

- **Nâng cấu hình máy:** sửa `db_instance_class = "db.t4g.large"` trong `terraform.tfvars`, rồi chạy `terraform apply`. Database khởi động lại, gián đoạn vài phút.
- **Khôi phục về một thời điểm:** trong giao diện RDS, chọn *Restore to point in time*. AWS tạo một database mới từ bản sao lưu (trong vòng 14 ngày).
- **Xoá toàn bộ:** đặt `deletion_protection = false` trong `database.tf`, chạy `terraform apply`, rồi `terraform destroy`. AWS sẽ chụp một bản `findb-final` trước khi xoá database. Hai bucket S3 phải được làm trống trước thì mới xoá được.

## Lưu ý an toàn

- File `terraform.tfstate` được tạo trong thư mục này và chứa mật khẩu của 3 tài khoản. Giữ file này trên laptop, sao lưu ở nơi an toàn, không đưa lên Git.
- Database không có địa chỉ công khai, và máy trung gian không mở cổng vào nào. Muốn vào được phải có quyền AWS (`ssm:StartSession`) và mật khẩu database.

## Nhật ký triển khai

- **09/12/2026:** triển khai lần đầu từ AWS CloudShell, tài khoản 262061931205, vùng ap-southeast-1. Kết quả: 48 tài nguyên, database PostgreSQL 16.13, bộ kiểm thử đạt 64/64, bản `pg_dump` đầu tiên đã lên S3.
- **Sửa sau triển khai:** máy trung gian `t4g.nano` hết bộ nhớ khi cài gói, nên script khởi động giờ thêm 1 GB swap trước khi cài. Tham số `rds.force_ssl` khai báo `apply_method = "pending-reboot"`, vì nếu không Terraform sẽ luôn báo có thay đổi.
