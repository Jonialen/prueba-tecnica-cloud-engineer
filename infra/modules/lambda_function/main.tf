# ============================================================================
#  Módulo lambda_function. IMPLEMENTADO y en uso (Lambda `salud`).
#  Empaqueta un directorio de services/ y crea rol, log group y función.
#  Por defecto la función solo puede escribir sus logs (mínimo privilegio).
# ============================================================================
data "archive_file" "zip" {
  type        = "zip"
  source_dir  = var.source_dir
  output_path = "${path.root}/.build/${var.nombre}.zip"
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = "${var.nombre}-rol"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = var.tags
}

# Log group gestionado por Terraform: retención definida y permisos acotados
# a este grupo (si lo crea Lambda sola, la retención es "para siempre").
resource "aws_cloudwatch_log_group" "this" {
  name              = "/aws/lambda/${var.nombre}"
  retention_in_days = var.retencion_logs_dias
  kms_key_id        = var.kms_key_arn
  tags              = var.tags
}

# Toda Lambda solo puede escribir en su propio log group; cualquier permiso
# adicional se suma explícitamente con var.politica_json. Se combina en un solo
# documento (y no con count) porque politica_json suele depender de ARNs que
# no se conocen hasta el apply.
data "aws_iam_policy_document" "logs" {
  statement {
    sid       = "EscribirLogsPropios"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.this.arn}:*"]
  }
}

data "aws_iam_policy_document" "permisos" {
  source_policy_documents = concat(
    [data.aws_iam_policy_document.logs.json],
    var.politica_json == null ? [] : [var.politica_json],
  )
}

resource "aws_iam_role_policy" "permisos" {
  name   = "${var.nombre}-permisos"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.permisos.json
}

resource "aws_lambda_function" "this" {
  function_name    = var.nombre
  role             = aws_iam_role.this.arn
  handler          = var.handler
  runtime          = var.runtime
  filename         = data.archive_file.zip.output_path
  source_code_hash = data.archive_file.zip.output_base64sha256
  timeout          = var.timeout
  memory_size      = var.memoria_mb

  environment {
    variables = var.variables_entorno
  }

  tags = var.tags

  depends_on = [aws_cloudwatch_log_group.this, aws_iam_role_policy.permisos]
}
