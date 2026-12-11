# ============================================================================
#  Módulo ingesta. ⬜ TU ENTREGABLE (ENUNCIADO.md, sección 3.2).
#
#  S3 (landing) --notificación--> SQS --event source mapping--> Lambda
#                                  └── DLQ (redrive policy)
#
#  Debe incluir, como mínimo:
#    · cola principal y DLQ, con su redrive policy y política de cola que solo
#      permita a ESTE bucket publicar en ella;
#    · notificación del bucket landing hacia la cola (solo los prefijos que
#      la Lambda sabe validar, solo archivos .csv);
#    · la Lambda de services/ingesta usando el módulo lambda_function, con una
#      política de mínimo privilegio (no la de por defecto);
#    · el event source mapping, con tamaño de lote y reporte de fallas
#      parciales;
#    · un visibility timeout coherente con el timeout de la Lambda.
#
#  Decide y documenta en DECISIONES.md: maxReceiveCount, batch size,
#  visibility timeout, retención de la DLQ.
# ============================================================================

data "aws_caller_identity" "actual" {}

locals {
  nombre_lambda = "${var.prefijo}-ingesta"
  # Solo los prefijos que la Lambda sabe validar (services/ingesta ESQUEMAS).
  prefijos = toset(var.prefijos_validos)
}

# ---------------------------------------------------------------------------
# Colas
# ---------------------------------------------------------------------------
resource "aws_sqs_queue" "dlq" {
  name                      = "${var.prefijo}-ingesta-dlq"
  message_retention_seconds = var.retencion_dlq_segundos
  sqs_managed_sse_enabled   = true
  tags                      = var.tags
}

resource "aws_sqs_queue" "principal" {
  name                       = "${var.prefijo}-ingesta"
  visibility_timeout_seconds = var.lambda_timeout * 6
  message_retention_seconds  = 4 * 24 * 3600
  receive_wait_time_seconds  = 20
  sqs_managed_sse_enabled    = true
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = var.max_receive_count
  })
  tags = var.tags
}

# La DLQ solo acepta mensajes redirigidos desde la cola principal.
resource "aws_sqs_queue_redrive_allow_policy" "dlq" {
  queue_url = aws_sqs_queue.dlq.id
  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.principal.arn]
  })
}

# Solo ESTE bucket, de ESTA cuenta, puede publicar en la cola.
data "aws_iam_policy_document" "cola" {
  statement {
    sid       = "SoloBucketLanding"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.principal.arn]
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [var.bucket_landing_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.actual.account_id]
    }
  }
}

resource "aws_sqs_queue_policy" "principal" {
  queue_url = aws_sqs_queue.principal.id
  policy    = data.aws_iam_policy_document.cola.json
}

resource "aws_s3_bucket_notification" "landing" {
  bucket = var.bucket_landing_id

  dynamic "queue" {
    for_each = local.prefijos
    content {
      queue_arn     = aws_sqs_queue.principal.arn
      events        = ["s3:ObjectCreated:*"]
      filter_prefix = queue.value
      filter_suffix = ".csv"
    }
  }

  depends_on = [aws_sqs_queue_policy.principal]
}

# ---------------------------------------------------------------------------
# Lambda con mínimo privilegio
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "lambda" {
  statement {
    sid     = "LeerLanding"
    actions = ["s3:GetObject", "s3:GetObjectVersion", "s3:GetObjectTagging", "s3:GetObjectVersionTagging"]
    # Solo los prefijos que procesa; nada fuera de ellos.
    resources = [for p in local.prefijos : "${var.bucket_landing_arn}/${p}*"]
  }
  statement {
    sid       = "EscribirCurado"
    actions   = ["s3:PutObject", "s3:PutObjectTagging", "s3:GetObject"] # GetObject: head_object
    resources = ["${var.bucket_curado_arn}/*"]
  }
  statement {
    sid       = "RegistroDeControl"
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem"]
    resources = [var.tabla_control_arn]
  }
  statement {
    sid       = "ConsumirCola"
    actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes"]
    resources = [aws_sqs_queue.principal.arn]
  }
}

module "lambda" {
  source              = "../lambda_function"
  nombre              = local.nombre_lambda
  source_dir          = var.source_dir
  timeout             = var.lambda_timeout
  memoria_mb          = 512
  retencion_logs_dias = var.retencion_logs_dias
  politica_json       = data.aws_iam_policy_document.lambda.json
  variables_entorno = {
    TABLA_CONTROL = var.tabla_control_nombre
    BUCKET_CURADO = var.bucket_curado_id
    LOG_LEVEL     = "INFO"
  }
  tags = var.tags
}

resource "aws_lambda_event_source_mapping" "cola" {
  event_source_arn                   = aws_sqs_queue.principal.arn
  function_name                      = module.lambda.arn
  batch_size                         = var.batch_size
  maximum_batching_window_in_seconds = 5
  function_response_types            = ["ReportBatchItemFailures"]

  scaling_config {
    maximum_concurrency = var.concurrencia_maxima
  }
}
