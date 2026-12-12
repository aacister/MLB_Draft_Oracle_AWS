# Start/Stop Lambdas and their schedules (2 PM / 4 PM Eastern, no payload, 2 retries).
# Needs aws_apigatewayv2_api.http from api.tf.

data "archive_file" "toggle" {
  type        = "zip"
  source_file = "${path.module}/lambda_src/toggle.py"
  output_path = "${path.module}/toggle.zip"
}

resource "aws_iam_role" "toggle" {
  name = "${var.name}-toggle"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "toggle_logs" {
  role       = aws_iam_role.toggle.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "toggle" {
  name = "toggle"
  role = aws_iam_role.toggle.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["rds:StartDBInstance", "rds:StopDBInstance"]
        Resource = aws_db_instance.main.arn
      },
      {
        Effect   = "Allow"
        Action   = "s3:PutBucketPolicy"
        Resource = aws_s3_bucket.site.arn
      },
      {
        Effect   = "Allow"
        Action   = "apigateway:PATCH"
        Resource = "arn:aws:apigateway:${var.region}::/apis/${aws_apigatewayv2_api.http.id}/stages/*"
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "toggle" {
  for_each          = toset(["start", "stop"])
  name              = "/aws/lambda/${var.name}-${each.key}"
  retention_in_days = 7
}

resource "aws_lambda_function" "toggle" {
  for_each         = toset(["start", "stop"])
  function_name    = "${var.name}-${each.key}"
  role             = aws_iam_role.toggle.arn
  runtime          = "python3.12"
  handler          = "toggle.${each.key}"
  filename         = data.archive_file.toggle.output_path
  source_code_hash = data.archive_file.toggle.output_base64sha256
  timeout          = 30
  memory_size      = 256

  environment {
    variables = {
      RDS_INSTANCE_ID = aws_db_instance.main.identifier
      API_ID          = aws_apigatewayv2_api.http.id
      SITE_BUCKET     = aws_s3_bucket.site.bucket
    }
  }

  depends_on = [aws_cloudwatch_log_group.toggle]
}

resource "aws_iam_role" "scheduler" {
  name = "${var.name}-scheduler"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "scheduler" {
  name = "invoke-toggle"
  role = aws_iam_role.scheduler.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "lambda:InvokeFunction"
      Resource = [for f in aws_lambda_function.toggle : f.arn]
    }]
  })
}

locals {
  schedules = {
    start = "cron(0 14 * * ? *)"
    stop  = "cron(0 16 * * ? *)"
  }
}

resource "aws_scheduler_schedule" "toggle" {
  for_each                     = local.schedules
  name                         = "${var.name}-${each.key}"
  schedule_expression          = each.value
  schedule_expression_timezone = "America/New_York"
  state                        = "ENABLED"

  flexible_time_window { mode = "OFF" }

  target {
    arn      = aws_lambda_function.toggle[each.key].arn
    role_arn = aws_iam_role.scheduler.arn
    retry_policy {
      maximum_event_age_in_seconds = 3540
      maximum_retry_attempts       = 2
    }
  }
}
