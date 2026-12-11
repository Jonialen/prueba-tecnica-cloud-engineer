# ============================================================================
#  Módulo observabilidad. ⬜ TU ENTREGABLE (ENUNCIADO.md, sección 3.4).
#
#  Tópico SNS de alertas y las alarmas de CloudWatch que decidas. Como
#  mínimo debe existir una alarma que se dispare cuando un archivo termina
#  en la DLQ. Justifica cada umbral en docs/OPERACION.md.
#
#  Retención de logs: la define el módulo lambda_function para TODAS las
#  Lambdas (cada una crea su log group con retencion_logs_dias). Aquí solo
#  se agregan alarmas y métricas derivadas de esos logs.
# ============================================================================

locals {
  acciones = [aws_sns_topic.alertas.arn]
}

resource "aws_sns_topic" "alertas" {
  name              = "${var.prefijo}-alertas"
  kms_master_key_id = "alias/aws/sns"
  tags              = var.tags
}

resource "aws_sns_topic_subscription" "email" {
  for_each  = toset(var.emails_alertas)
  topic_arn = aws_sns_topic.alertas.arn
  protocol  = "email"
  endpoint  = each.value
}

# 1. Un archivo terminó en la DLQ: no llegó al ETL. Siempre requiere acción.
resource "aws_cloudwatch_metric_alarm" "dlq_con_mensajes" {
  alarm_name          = "${var.prefijo}-ingesta-dlq-con-mensajes"
  alarm_description   = "Hay mensajes en la DLQ de ingesta. Runbook: docs/OPERACION.md#3"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = var.dlq_nombre }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.acciones
  ok_actions          = local.acciones
  tags                = var.tags

  # LocalStack 4.12 no persiste los tags de las alarmas: sin esto, cada plan
  # muestra un cambio de tags_all. En AWS los tags se aplican al crear.
  lifecycle {
    ignore_changes = [tags_all]
  }
}

# 2. La ingesta está trabada: el mensaje más viejo lleva más de 15 minutos.
resource "aws_cloudwatch_metric_alarm" "cola_atrasada" {
  alarm_name          = "${var.prefijo}-ingesta-cola-atrasada"
  alarm_description   = "La cola de ingesta no se está vaciando (mensaje más viejo > 15 min)."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  dimensions          = { QueueName = var.cola_nombre }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 900
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.acciones
  ok_actions          = local.acciones
  tags                = var.tags

  # LocalStack 4.12 no persiste los tags de las alarmas: sin esto, cada plan
  # muestra un cambio de tags_all. En AWS los tags se aplican al crear.
  lifecycle {
    ignore_changes = [tags_all]
  }
}

# 3. El origen rompió el contrato: archivo RECHAZADO (vacío, encabezado distinto).
resource "aws_cloudwatch_log_metric_filter" "rechazados" {
  name           = "${var.prefijo}-ingesta-rechazados"
  log_group_name = var.log_group_ingesta
  pattern        = "rechazado"
  metric_transformation {
    name          = "ArchivosRechazados"
    namespace     = "InventarioOptimo/Ingesta"
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_metric_alarm" "rechazados" {
  alarm_name          = "${var.prefijo}-ingesta-archivo-rechazado"
  alarm_description   = "Llegó un archivo que no cumple el contrato. Avisar al origen; no se reintenta."
  namespace           = "InventarioOptimo/Ingesta"
  metric_name         = "ArchivosRechazados"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.acciones
  tags                = var.tags

  # LocalStack 4.12 no persiste los tags de las alarmas: sin esto, cada plan
  # muestra un cambio de tags_all. En AWS los tags se aplican al crear.
  lifecycle {
    ignore_changes = [tags_all]
  }
}

# 4. La función se cae (no confundir con fallas por mensaje, que maneja el
#    código y terminan en la DLQ): error de import, timeout, memoria.
resource "aws_cloudwatch_metric_alarm" "lambda_errores" {
  for_each            = toset(var.lambdas)
  alarm_name          = "${each.key}-errores"
  alarm_description   = "La Lambda ${each.key} terminó con error."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = each.key }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.acciones
  tags                = var.tags

  # LocalStack 4.12 no persiste los tags de las alarmas: sin esto, cada plan
  # muestra un cambio de tags_all. En AWS los tags se aplican al crear.
  lifecycle {
    ignore_changes = [tags_all]
  }
}

resource "aws_cloudwatch_metric_alarm" "lambda_throttles" {
  for_each            = toset(var.lambdas)
  alarm_name          = "${each.key}-throttles"
  alarm_description   = "La Lambda ${each.key} está siendo limitada por concurrencia."
  namespace           = "AWS/Lambda"
  metric_name         = "Throttles"
  dimensions          = { FunctionName = each.key }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 2
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.acciones
  tags                = var.tags

  # LocalStack 4.12 no persiste los tags de las alarmas: sin esto, cada plan
  # muestra un cambio de tags_all. En AWS los tags se aplican al crear.
  lifecycle {
    ignore_changes = [tags_all]
  }
}

# 5. La API de control devuelve errores de servidor.
resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  alarm_name          = "${var.prefijo}-api-5xx"
  alarm_description   = "La API de control devuelve 5XX."
  namespace           = "AWS/ApiGateway"
  metric_name         = "5XXError"
  dimensions          = { ApiName = var.api_nombre, Stage = var.api_stage }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.acciones
  tags                = var.tags

  # LocalStack 4.12 no persiste los tags de las alarmas: sin esto, cada plan
  # muestra un cambio de tags_all. En AWS los tags se aplican al crear.
  lifecycle {
    ignore_changes = [tags_all]
  }
}
