# Hạ tầng AWS cho findb

Mã Terraform trong thư mục này tạo toàn bộ hạ tầng ở vùng Singapore (`ap-southeast-1`) bằng một lệnh, và xoá được cũng bằng một lệnh.

## Những gì sẽ được tạo

| Thành phần | Cấu hình |
| --- | --- |
| Mạng riêng (VPC) | 1 subnet công khai cho máy trung gian, 2 subnet riêng cho database (không ra internet) |
| Database | RDS PostgreSQL 16, `db.t4g.medium`, gp3 100 GB tự mở rộng tới 500 GB, mã hoá, bắt buộc TLS, sao lưu 14 ngày, bật chống xoá nhầm |
| Máy trung gian | EC2 `t4g.small`, không mở cổng vào nào. Đường vào chính: Tailscale (subnet router, chỉ quảng bá subnet database và DNS của VPC); dự phòng: AWS Session Manager. Chạy `pg_dump` lên S3 mỗi sáng thứ Hai (03:00 giờ VN) |
| Lưu trữ S3 | `findb-raw-<mã tài khoản>`: dữ liệu thô, giữ vĩnh viễn, sau 90 ngày chuyển sang lớp rẻ hơn. `findb-backup-<mã tài khoản>`: bản `pg_dump`, giữ khoảng một năm |
| Mật khẩu | Tài khoản quản trị do AWS tự tạo và xoay vòng; 3 tài khoản `findb_loader`, `findb_owner`, `findb_reader` sinh ngẫu nhiên. Tất cả nằm trong Secrets Manager |
| Cảnh báo qua email | Ổ đĩa còn dưới 10 GB, CPU cao, tín dụng CPU sắp cạn, thiếu bộ nhớ; chi phí **của dự án** vượt 80% của 250 USD hoặc dự báo vượt 250 USD |
| FinLens trial runtime | Python 3.12 venv on the bastion (`/opt/findb`) with finlens 1.5.0, pandas, pyarrow, psycopg; service `findb-finlens-trial` (timer installed disabled); log group `/findb/finlens-trial` (30 days). See *FinLens trial runtime on the bastion* |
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
| Máy trung gian `t4g.small` | khoảng 15 |
| Địa chỉ IPv4 công khai của máy trung gian | khoảng 3,7 (0,005 USD/giờ) |
| Secrets Manager (5 secret: quản trị, 3 tài khoản ứng dụng, `findb/tailscale-authkey`) | khoảng 2 (0,40 USD/secret) |
| S3, sao lưu tự động, truyền dữ liệu | vài USD |
| **Tổng** | **khoảng 110** |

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

## Access via Tailscale

Tailscale is the primary path to PostgreSQL; the Session Manager tunnel is the fallback. The bastion `findb-bastion` is a Tailscale subnet router: it joins the tailnet at first boot with `tag:findb` and advertises only `10.20.10.0/23` (both database subnets) and `10.20.0.2/32` (the VPC DNS resolver). It accepts no inbound connection from the internet and offers no Tailscale SSH.

**Prerequisites (done by Thinh in the Tailscale admin console and AWS):**

- Personal tailnet with two-factor authentication and device approval.
- ACL: `tag:findb` owned by Thinh; Thinh's devices may reach `10.20.10.0/23` on tcp 5432 and the bastion on tcp 443, and `10.20.0.2/32` on udp/tcp 53; nothing else.
- Split DNS: `ap-southeast-1.rds.amazonaws.com` resolved by nameserver `10.20.0.2`.
- Auth key (tagged `tag:findb`, pre-approved, single-use, not ephemeral) stored in Secrets Manager as `findb/tailscale-authkey`. The bastion reads it at boot; nobody else needs to see it.

**After the bastion is created or replaced:**

1. In the admin console, *Machines*: check that `findb-bastion` is connected and carries `tag:findb`.
2. Under *Edit route settings*, approve the two subnet routes unless the ACL approves them automatically (`autoApprovers`).
3. On the bastion (Session Manager shell) `sudo tailscale status` shows the node as online; `sudo journalctl -u tailscaled` and `/var/log/cloud-init-output.log` show the first-boot log, which never contains the key.

If the join fails (unreadable secret, expired or used key, control plane unreachable), `tailscale up` gives up after 120 seconds, the log says why, and the rest of boot continues: the weekly dump and the Session Manager fallback work as usual. To retry from a Session Manager shell: put a fresh auth key (tagged `tag:findb`, pre-approved, single-use) into the secret, since the old one may be used or expired. If `sudo tailscale status` shows a state other than logged out (for example `NeedsMachineAuth` or `Stopped`), run `sudo tailscale logout` first, because the script skips the join for a node that is not logged out. Then run the first-boot script again: `sudo bash /var/lib/cloud/instance/scripts/part-001`. Every step in it is safe to repeat.

**Connect with psql from a device in the tailnet** (Tailscale running, no tunnel needed). The RDS hostname resolves to its private address through split DNS, and traffic flows through the bastion:

```bash
cd findb
DBHOST="$(terraform -chdir=infra output -raw db_host)"
dig +short "$DBHOST"                # expect a 10.20.10.x or 10.20.11.x address
S="$(aws secretsmanager get-secret-value --region ap-southeast-1 --secret-id findb/reader --query SecretString --output text)"
export PGUSER="$(jq -r .username <<<"$S")" PGPASSWORD="$(jq -r .password <<<"$S")"; unset S
psql "host=$DBHOST port=5432 dbname=findb sslmode=require"
```

Graphical tools connect the same way: host = the RDS hostname, port 5432, database `findb`, SSL `require`.

**Fallback:** if Tailscale is down or the account is locked, use the Session Manager tunnel as in *Dùng hằng ngày*: `./scripts/tunnel.sh` in one window, then `./scripts/psql.sh` (port 5433 on `localhost`).

## Rotating the Tailscale auth key

The auth key is single-use and is read only when a new bastion joins the tailnet. A running or rebooted bastion keeps its node identity, so a new key is needed only when the bastion is replaced (for example after a change to its user data, or `terraform apply -replace=aws_instance.bastion`). Auth keys also expire (after at most 90 days), so a key that was never used can still be invalid by the time of the next replacement. Tailscale disables node key expiry for tagged devices by default; keep it that way for `findb-bastion` in the admin console.

**Reading a plan:** if `terraform plan` shows `aws_instance.bastion` with `must be replaced`, put a fresh key (tagged `tag:findb`, pre-approved, single-use) into `findb/tailscale-authkey` before running apply, following the steps below.

1. In the Tailscale admin console, *Settings → Keys*: generate an auth key that is tagged `tag:findb`, pre-approved, single-use and not ephemeral.
2. In the AWS console, Secrets Manager → `findb/tailscale-authkey` → *Retrieve secret value* → *Edit*: paste the key as plain text and save. Do not pass the key on a command line, where it would stay in shell history.
3. In the admin console, remove the old `findb-bastion` machine, so the new instance can take the same name.
4. Replace the bastion through Terraform (plan reviewed by Thinh before apply), then follow *After the bastion is created or replaced* above.
5. Revoke any unused older key under *Settings → Keys*.

## FinLens trial runtime on the bastion

The FinLens trial loader (FDB-TASK-10) runs on the bastion, inside the VPC (FDB-ADR-46, FDB-TASK-12). Long-term, the ingestion pipeline moves to ECS Fargate and this access is removed.

**Permissions** (inline policy `findb-finlens-trial` on the bastion role, `finlens_trial.tf`):

| Access | Scope |
| --- | --- |
| `secretsmanager:GetSecretValue` | `findb/finlens-api-key` and `findb/loader` only, by exact ARN |
| `s3:PutObject`, `s3:AbortMultipartUpload` | `findb-raw-<account>/raw/finlens/*` only; no read, list or delete. Idempotency is kept in `gov.raw_record`, and bucket versioning keeps any overwritten object |
| `logs:CreateLogStream`, `logs:PutLogEvents` | Log group `/findb/finlens-trial` only (30-day retention) |
| `sns:Publish` | Topic `findb-alerts` only |

The FinLens key secret is created and filled by Thinh outside Terraform (`finlens_api_key_secret_name`, default `findb/finlens-api-key`); Terraform reads only its ARN. If that secret is encrypted with a customer-managed KMS key rather than the default `aws/secretsmanager` key, the role also needs `kms:Decrypt` on that key.

**Runtime.** `scripts/bastion/` holds everything installed on the bastion. Nothing is in user data, so installing or updating the runtime never replaces the bastion.

| Path on the bastion | Content |
| --- | --- |
| `/opt/findb/venv` | Python 3.12 venv built only from `requirements-finlens-trial.txt`: every package pinned to one aarch64 wheel with its sha256 (`--require-hashes --only-binary=:all: --no-deps`) |
| `/opt/findb/lib/findb_runtime.py` | The only way the loader gets its FinLens client and database connection (secret handling below) |
| `/opt/findb/app/ingest/` | Loader code, copied from the repository's `ingest/` at install time |
| `/opt/findb/etc/rds-ca-bundle.pem` | RDS CA bundle for the region, downloaded from the AWS trust store at install time; checked against `scripts/bastion/rds-ca-bundle.sha256` when a hash is pinned there |
| `/opt/findb/etc/finlens-trial.env` | Non-secret settings: region, secret names, log group, topic ARN, raw bucket and prefix, loader module (default `ingest.finlens_trial`) |
| `findb-finlens-trial.service` | One run as system user `findb` (no login), sandboxed (no capabilities, read-only system, private `/tmp` and devices, IPv4/IPv6/Unix sockets only; `systemd-analyze security findb-finlens-trial` shows the rest), `MemoryMax=1400M` so Tailscale and the weekly dump stay responsive |
| `findb-finlens-trial.timer` | Mon–Fri 18:15 Vietnam time. Installed **disabled**; enabled only when Thinh decides the trial starts |

Each run's output is redacted, kept on the bastion for 30 days (`/var/lib/findb-finlens-trial/logs/`) and shipped to CloudWatch stream `<host>/<run id>` when the run ends. Any result of the unit other than success publishes an alert to `findb-alerts` with the run id and result only: a loader error, a failed log upload, an early abort of the wrapper, the 3-hour timeout or an out-of-memory kill. The post-stop handler (`finlens-trial-poststop`) ships a killed run's partial log before alerting.

**Operating it** (from a checkout with Terraform initialised, in CloudShell, Linux or macOS, after the plan with `finlens_trial.tf` has been applied; every command goes through SSM Run Command and prints the command's output):

```bash
./scripts/bastion_ssm.sh install      # install or update the venv, helper, units and ingest/ code; ends with a self-check
./scripts/bastion_ssm.sh check        # packages, secrets readable and non-empty, database login as findb_loader; no FinLens call
./scripts/bastion_ssm.sh run [ARGS]   # start one run now with the loader's arguments
./scripts/bastion_ssm.sh status       # service and timer state, last 100 log lines
./scripts/bastion_ssm.sh timer-on     # daily runs; timer-off stops them
```

**Secret handling** (FDB-ADR-7; review FDB-REV-20 finding T1-10). The loader obtains secrets only through `findb_runtime`:

- `finlens_client()` reads `findb/finlens-api-key` with boto3, keeps it in memory, and refuses to start if the value is empty or malformed. Accepted formats: the plain key, or JSON `{"api_key": "..."}`.
- The SDK's fallbacks are closed: every `FINLENS_*` variable (`FINLENS_API_KEY`, `FINLENS_BASE_URL`, `FINLENS_CA_BUNDLE`, ...) is removed by the run wrapper and again by the helper, and the helper refuses to start if `./finlens.toml`, `~/.config/finlens/config.toml` or `$XDG_CONFIG_HOME/finlens/config.toml` exists. `api_key`, `base_url`, `profile` and `ca_bundle` cannot be passed by the caller.
- `base_url` is pinned to `https://api-py.finlens.vn/v1`, the SDK 1.5.0 default, so the key can go nowhere else.
- `loader_connect()` reads `findb/loader` the same way and connects to RDS as `findb_loader` with `sslmode=verify-full` against the RDS CA bundle; the password is never in the environment or a file. Host, port, database, user, password and TLS settings cannot be overridden by the caller.
- Logging: tracebacks are the standard format, never with frame locals; anything shaped like a FinLens key (`flk_...`) is redacted from log lines, the journal and CloudWatch; SNS messages carry no data values.
- Never put the key in `finlens-trial.env`, the unit, a `finlens.toml` or a command line.

## Thay đổi về sau

- **Nâng cấu hình máy:** sửa `db_instance_class = "db.t4g.large"` trong `terraform.tfvars`, rồi chạy `terraform apply`. Database khởi động lại, gián đoạn vài phút.
- **Khôi phục về một thời điểm:** trong giao diện RDS, chọn *Restore to point in time*. AWS tạo một database mới từ bản sao lưu (trong vòng 14 ngày).
- **Xoá toàn bộ:** đặt `deletion_protection = false` trong `database.tf`, chạy `terraform apply`, rồi `terraform destroy`. AWS sẽ chụp một bản `findb-final` trước khi xoá database. Hai bucket S3 phải được làm trống trước thì mới xoá được.

## Lưu ý an toàn

- File `terraform.tfstate` được tạo trong thư mục này và chứa mật khẩu của 3 tài khoản. Giữ file này trên laptop, sao lưu ở nơi an toàn, không đưa lên Git.
- Database không có địa chỉ công khai, và máy trung gian không mở cổng vào nào. Muốn vào được phải có một thiết bị đã được duyệt trong tailnet của Thinh (hoặc quyền AWS `ssm:StartSession` cho đường dự phòng) và mật khẩu database.

## Nhật ký triển khai

- **09/12/2026:** triển khai lần đầu từ AWS CloudShell, tài khoản 262061931205, vùng ap-southeast-1. Kết quả: 48 tài nguyên, database PostgreSQL 16.13, bộ kiểm thử đạt 64/64, bản `pg_dump` đầu tiên đã lên S3.
- **Sửa sau triển khai:** máy trung gian `t4g.nano` hết bộ nhớ khi cài gói, nên script khởi động giờ thêm 1 GB swap trước khi cài. Tham số `rds.force_ssl` khai báo `apply_method = "pending-reboot"`, vì nếu không Terraform sẽ luôn báo có thay đổi.
