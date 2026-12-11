# Three container Lambdas (x86_64: worker, mcp-draft, mcp-brave-search), two roles,
# memory bucket, log groups. Environment values copied from the live functions.
# Secrets come from variables. The rag-indexer and ingest endpoint are not rebuilt.

variable "openai_api_key" {
  type      = string
  sensitive = true
}

variable "brave_api_key" {
  type      = string
  sensitive = true
}

resource "aws_s3_bucket" "memory" {
  bucket        = "${var.name}-memory-${local.account_id}"
  force_destroy = true # RAG/memory data is rebuilt on construct
}

locals {
  worker_name = "${var.name}-worker"
  worker_arn  = "arn:aws:lambda:${var.region}:${local.account_id}:function:${local.worker_name}"
  mcp_arns    = ["arn:aws:lambda:${var.region}:${local.account_id}:function:${var.name}-mcp-*"]

  base_env = {
    PATH                   = "/var/lang/bin:/usr/local/bin:/usr/bin/:/bin:/opt/bin"
    HOME                   = "/tmp"
    NPM_CONFIG_CACHE       = "/tmp/.npm"
    NPM_CONFIG_PREFIX      = "/tmp/npm-global"
    API_URL                = aws_apigatewayv2_api.http.api_endpoint
    USE_POSTGRESQL         = "true"
    DEPLOYMENT_ENVIRONMENT = "LAMBDA"
    DEPLOYMENT_ENV         = "LAMBDA"
    AWS_REGION_NAME        = var.region
    OPENAI_API_KEY         = var.openai_api_key
    BRAVE_API_KEY          = var.brave_api_key
    DB_URL                 = "postgresql://${aws_db_instance.main.username}:${random_password.db.result}@${aws_db_instance.main.address}:5432/${aws_db_instance.main.db_name}"
    DB_SECRET_ARN          = aws_secretsmanager_secret.db.arn
    S3_MEMORY_BUCKET       = aws_s3_bucket.memory.bucket
  }

  orchestrator_env = {
    DRAFT_MCP_LAMBDA            = "${var.name}-mcp-draft"
    BRAVE_SEARCH_MCP_LAMBDA     = "${var.name}-mcp-brave-search"
    KNOWLEDGEBASE_MCP_LAMBDA    = "${var.name}-mcp-knowledgebase" # no such Lambda exists today either
    WORKER_LAMBDA_FUNCTION_NAME = local.worker_name
  }

  fns = {
    worker = {
      name = local.worker_name, repo = "worker", tag = "latest",
      memory = 512, timeout = 900, role = "app",
      extra = tomap(local.orchestrator_env)
    }
    mcp_draft = {
      name = "${var.name}-mcp-draft", repo = "mcp", tag = "draft-latest",
      memory = 512, timeout = 300, role = "mcp",
      extra = tomap({
        S3_BUCKET           = "mlbdraftoracle-sqlite-${local.account_id}" # legacy; bucket does not exist today either
        ENVIRONMENT         = "production"
        WORKER_LAMBDA_NAME  = local.worker_name
      })
    }
    mcp_brave = {
      name = "${var.name}-mcp-brave-search", repo = "mcp", tag = "brave-search-latest",
      memory = 128, timeout = 60, role = "mcp",
      extra = tomap({
        ENVIRONMENT        = "production"
        WORKER_LAMBDA_NAME = local.worker_name
      })
    }
  }
}

# ---- roles (scoped; the old ones had RDS/S3 full access) ----

locals {
  assume_lambda = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role" "app" {
  name               = "${var.name}-app"
  assume_role_policy = local.assume_lambda
}

resource "aws_iam_role" "mcp" {
  name               = "${var.name}-mcp"
  assume_role_policy = local.assume_lambda
}

# Logs + VPC network interfaces
resource "aws_iam_role_policy_attachment" "vpc_app" {
  role       = aws_iam_role.app.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "vpc_mcp" {
  role       = aws_iam_role.mcp.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy" "app" {
  name = "app"
  role = aws_iam_role.app.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = aws_secretsmanager_secret.db.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.memory.arn, "${aws_s3_bucket.memory.arn}/*"]
      },
      {
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = concat(local.mcp_arns, [local.worker_arn])
      },
    ]
  })
}

resource "aws_iam_role_policy" "mcp" {
  name = "mcp"
  role = aws_iam_role.mcp.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = aws_secretsmanager_secret.db.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.memory.arn, "${aws_s3_bucket.memory.arn}/*"]
      },
      {
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = local.mcp_arns
      },
    ]
  })
}

# ---- functions ----

resource "aws_cloudwatch_log_group" "app" {
  for_each          = local.fns
  name              = "/aws/lambda/${each.value.name}"
  retention_in_days = 7
}

resource "aws_lambda_function" "app" {
  for_each      = local.fns
  function_name = each.value.name
  package_type  = "Image"
  image_uri     = "${aws_ecr_repository.repo[each.value.repo].repository_url}:${each.value.tag}"
  architectures = ["x86_64"]
  role          = each.value.role == "mcp" ? aws_iam_role.mcp.arn : aws_iam_role.app.arn
  memory_size   = each.value.memory
  timeout       = each.value.timeout

  vpc_config {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  environment {
    variables = merge(local.base_env, each.value.extra)
  }

  depends_on = [
    aws_cloudwatch_log_group.app,
    aws_iam_role_policy_attachment.vpc_app,
    aws_iam_role_policy_attachment.vpc_mcp,
    aws_nat_gateway.nat,
    aws_route_table_association.private,
  ]
}
