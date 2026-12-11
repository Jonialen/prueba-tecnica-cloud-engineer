# ============================================================================
#  Módulo s3_bucket. Se reutiliza en local y en prod.
#  Valores por defecto seguros: privado (ACLs deshabilitadas), bloqueo de
#  acceso público, cifrado en reposo, versionado y solo TLS.
# ============================================================================
resource "aws_s3_bucket" "this" {
  bucket        = var.nombre
  force_destroy = var.force_destroy
  tags          = var.tags
}

# ACLs deshabilitadas: el acceso se controla solo con IAM y políticas de bucket.
resource "aws_s3_bucket_ownership_controls" "this" {
  bucket = aws_s3_bucket.this.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "this" {
  bucket                  = aws_s3_bucket.this.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  bucket = aws_s3_bucket.this.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.kms_key_arn == null ? "AES256" : "aws:kms"
      kms_master_key_id = var.kms_key_arn
    }
    bucket_key_enabled = var.kms_key_arn != null
  }
}

resource "aws_s3_bucket_versioning" "this" {
  bucket = aws_s3_bucket.this.id
  versioning_configuration {
    status = var.versionado ? "Enabled" : "Suspended"
  }
}

# Las versiones anteriores se conservan para auditoría y reproceso, pero no
# para siempre.
resource "aws_s3_bucket_lifecycle_configuration" "this" {
  count  = var.versionado ? 1 : 0
  bucket = aws_s3_bucket.this.id
  rule {
    id     = "expirar-versiones-anteriores"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = var.dias_versiones_anteriores
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

data "aws_iam_policy_document" "solo_tls" {
  statement {
    sid       = "DenegarSinTLS"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.this.arn, "${aws_s3_bucket.this.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "this" {
  bucket     = aws_s3_bucket.this.id
  policy     = data.aws_iam_policy_document.solo_tls.json
  depends_on = [aws_s3_bucket_public_access_block.this]
}
