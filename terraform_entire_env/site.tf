# Frontend bucket, ECR repos and billing alarm. All destroyable to leave $0.

locals {
  site_bucket = "mlbdraftoracle-site-${local.account_id}"
}

resource "aws_s3_bucket" "site" {
  bucket        = local.site_bucket
  force_destroy = true # destroy deletes the contents too
}

resource "aws_s3_bucket_website_configuration" "site" {
  bucket = aws_s3_bucket.site.id
  index_document { suffix = "index.html" }
  error_document { key = "index.html" }
}

resource "aws_s3_bucket_public_access_block" "site" {
  bucket                  = aws_s3_bucket.site.id
  block_public_acls       = false
  block_public_policy     = false
  ignore_public_acls      = false
  restrict_public_buckets = false
}

resource "aws_s3_bucket_policy" "site" {
  bucket     = aws_s3_bucket.site.id
  depends_on = [aws_s3_bucket_public_access_block.site]
  # The Start/Stop Lambdas rewrite this policy (allow/deny) on schedule.
  lifecycle { ignore_changes = [policy] }
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = "*"
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.site.arn}/*"
    }]
  })
}

# Two repos: worker, and mcp (draft + brave-search tags).
resource "aws_ecr_repository" "repo" {
  for_each     = toset(["worker", "mcp"])
  name         = "${var.name}-${each.key}"
  force_delete = true # destroy deletes the images too
}

resource "aws_budgets_budget" "guard" {
  name         = "${var.name}-one-dollar"
  budget_type  = "COST"
  limit_amount = "1"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }
}

output "site_url" {
  value = "http://${aws_s3_bucket_website_configuration.site.website_endpoint}"
}

output "ecr_urls" {
  value = { for k, r in aws_ecr_repository.repo : k => r.repository_url }
}
