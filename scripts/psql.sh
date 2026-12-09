#!/usr/bin/env bash
# Mở psql bằng một tài khoản: reader (mặc định), loader, owner hoặc admin. Cần đường hầm đang mở.
source "$(dirname "$0")/_common.sh"
use_account "${1:-reader}"
check_tunnel
shift || true
exec psql "$@"
