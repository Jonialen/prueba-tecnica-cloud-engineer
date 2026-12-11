# ============================================================================
#  Entorno de producción (AWS real). En esta prueba NO se aplica: solo se
#  valida y se planifica. No necesitas cuenta de AWS para `terraform validate`.
# ============================================================================
terraform {
  required_version = ">= 1.6, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.80"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.6"
    }
  }

  # Estado remoto creado por infra/bootstrap (S3 versionado y cifrado + lock
  # en DynamoDB). El bucket depende del id de cuenta, así que se completa al
  # iniciar:  terraform init -backend-config="bucket=inv-tfstate-<cuenta>"
  backend "s3" {
    key            = "prod/terraform.tfstate"
    region         = "us-east-1"
    dynamodb_table = "inv-tfstate-lock"
    encrypt        = true
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = local.tags
  }
}
