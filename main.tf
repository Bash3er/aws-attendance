terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
  }
}

provider "aws" {
  region = "ap-southeast-2"
}

variable "register_number" {
  type        = string
  description = "Lowercase register number, optionally followed by a unique suffix."
  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]{0,28}[a-z0-9])?$", var.register_number))
    error_message = "Use 1-30 lowercase letters, digits, or internal hyphens."
  }
}

variable "force_destroy" {
  type        = bool
  default     = false
  description = "Allow Terraform to permanently delete objects and versions during destroy."
}

locals {
  buckets = {
    input  = "attendance-in-${var.register_number}"
    output = "attendance-out-${var.register_number}"
  }
  function_name = "attendance-summary-${var.register_number}"
}

data "aws_caller_identity" "current" {}

resource "aws_s3_bucket" "attendance" {
  for_each      = local.buckets
  bucket        = each.value
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_public_access_block" "attendance" {
  for_each                = aws_s3_bucket.attendance
  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "attendance" {
  for_each = aws_s3_bucket.attendance
  bucket   = each.value.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "input" {
  bucket     = aws_s3_bucket.attendance["input"].id
  depends_on = [aws_s3_bucket_versioning.attendance]

  rule {
    id     = "expire-input"
    status = "Enabled"
    filter {}
    expiration {
      days = 7
    }
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
  }

  rule {
    id     = "remove-expired-delete-markers"
    status = "Enabled"
    filter {}
    expiration {
      expired_object_delete_marker = true
    }
  }
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.function_name}"
  retention_in_days = 7
}

resource "aws_iam_role" "lambda" {
  name = local.function_name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "lambda" {
  name = "attendance-objects-and-logs"
  role = aws_iam_role.lambda.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "s3:GetObjectVersion"
        Resource = "${aws_s3_bucket.attendance["input"].arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = "s3:PutObject"
        Resource = "${aws_s3_bucket.attendance["output"].arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${trimsuffix(aws_cloudwatch_log_group.lambda.arn, ":*")}:log-stream:*"
      }
    ]
  })
}

data "archive_file" "lambda" {
  type        = "zip"
  source_file = "${path.module}/lambda_function.py"
  output_path = "${path.module}/lambda-deployment.zip"
}

resource "aws_lambda_function" "attendance" {
  function_name    = local.function_name
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.13"
  handler          = "lambda_function.lambda_handler"
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256
  timeout          = 30

  environment {
    variables = {
      OUTPUT_BUCKET = aws_s3_bucket.attendance["output"].id
    }
  }

  depends_on = [aws_iam_role_policy.lambda, aws_cloudwatch_log_group.lambda]
}

resource "aws_lambda_permission" "s3" {
  statement_id   = "AllowAttendanceInput"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.attendance.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.attendance["input"].arn
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_s3_bucket_notification" "input" {
  bucket = aws_s3_bucket.attendance["input"].id
  lambda_function {
    lambda_function_arn = aws_lambda_function.attendance.arn
    events              = ["s3:ObjectCreated:*"]
  }
  depends_on = [aws_lambda_permission.s3, aws_s3_bucket_versioning.attendance]
}

output "input_bucket" {
  value = aws_s3_bucket.attendance["input"].id
}

output "output_bucket" {
  value = aws_s3_bucket.attendance["output"].id
}

output "log_group" {
  value = aws_cloudwatch_log_group.lambda.name
}
