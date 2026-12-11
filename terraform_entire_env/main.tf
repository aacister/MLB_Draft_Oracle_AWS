terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random  = { source = "hashicorp/random" }
    archive = { source = "hashicorp/archive" }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "mlb-draft-oracle", ManagedBy = "terraform" }
  }
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "name" {
  type    = string
  default = "mlbo"
}

variable "alert_email" {
  type        = string
  description = "Email for the $1 budget alarm"
}

data "aws_caller_identity" "me" {}

locals {
  account_id = data.aws_caller_identity.me.account_id
  azs        = ["${var.region}a", "${var.region}b"]
}
