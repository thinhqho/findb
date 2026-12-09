resource "aws_sns_topic" "alerts" {
  name = "${local.name}-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

locals {
  db_alarms = {
    low-storage = {
      metric      = "FreeStorageSpace"
      comparison  = "LessThanThreshold"
      threshold   = 10 * 1024 * 1024 * 1024 # 10 GB
      periods     = 1
      description = "Database con duoi 10 GB dung luong trong"
    }
    cpu-credits-low = {
      metric      = "CPUCreditBalance"
      comparison  = "LessThanThreshold"
      threshold   = 20
      periods     = 3
      description = "Tin dung CPU sap can: may cham hoac phat sinh phi; can nhac nang len db.t4g.large"
    }
    cpu-high = {
      metric      = "CPUUtilization"
      comparison  = "GreaterThanThreshold"
      threshold   = 80
      periods     = 6
      description = "CPU tren 80% trong 30 phut"
    }
    low-memory = {
      metric      = "FreeableMemory"
      comparison  = "LessThanThreshold"
      threshold   = 256 * 1024 * 1024 # 256 MB
      periods     = 3
      description = "Bo nho trong duoi 256 MB"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "db" {
  for_each            = local.db_alarms
  alarm_name          = "${local.name}-${each.key}"
  alarm_description   = each.value.description
  namespace           = "AWS/RDS"
  metric_name         = each.value.metric
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = each.value.periods
  comparison_operator = each.value.comparison
  threshold           = each.value.threshold
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_budgets_budget" "monthly" {
  name         = "${local.name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # Chỉ tính chi phí của tài nguyên mang nhãn Project của dự án, không tính các việc khác trong tài khoản.
  # Bộ lọc chỉ có tác dụng sau khi nhãn Project được bật làm nhãn phân bổ chi phí (xem README).
  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:Project$%s", var.project)]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alert_email]
  }
}

# Bật nhãn Project làm nhãn phân bổ chi phí: chi phí của dự án tách riêng được trong Cost Explorer và trong budget ở trên.
# Billing chỉ nhận một nhãn sau khi đã thấy nó trên tài nguyên (thường trong vòng 24 giờ), nên mặc định tắt.
resource "aws_ce_cost_allocation_tag" "project" {
  count   = var.activate_cost_allocation_tag ? 1 : 0
  tag_key = "Project"
  status  = "Active"
}

# Nhóm tài nguyên: một trang trong AWS Console liệt kê mọi tài nguyên mang nhãn Project của dự án
resource "aws_resourcegroups_group" "project" {
  name        = "${local.name}-resources"
  description = "Tat ca tai nguyen cua du an ${var.project}"
  resource_query {
    query = jsonencode({
      ResourceTypeFilters = ["AWS::AllSupported"]
      TagFilters          = [{ Key = "Project", Values = [var.project] }]
    })
  }
}
