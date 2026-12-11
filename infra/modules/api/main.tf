# ============================================================================
#  Módulo api. ⬜ TU ENTREGABLE (ENUNCIADO.md, sección 3.3).
#
#  API Gateway REST (v1) con proxy integration hacia la Lambda de
#  services/api_archivos. Rutas: GET /archivos y GET /salud.
#
#  Nota: usa REST API (aws_api_gateway_*). La HTTP API (apigatewayv2) no está
#  disponible en la versión de LocalStack que trae el repositorio.
#
#  La Lambda solo necesita leer la tabla de control por el índice
#  `por_fecha`: su política debe reflejarlo.
# ============================================================================

locals {
  rutas = toset(["archivos", "salud"])
}

# La Lambda solo consulta la tabla de control por el índice por_fecha.
data "aws_iam_policy_document" "lambda" {
  statement {
    sid       = "ConsultarPorFecha"
    actions   = ["dynamodb:Query"]
    resources = ["${var.tabla_control_arn}/index/por_fecha"]
  }
}

module "lambda" {
  source              = "../lambda_function"
  nombre              = "${var.prefijo}-api-archivos"
  source_dir          = var.source_dir
  timeout             = 10
  retencion_logs_dias = var.retencion_logs_dias
  politica_json       = data.aws_iam_policy_document.lambda.json
  variables_entorno = {
    TABLA_CONTROL = var.tabla_control_nombre
  }
  tags = var.tags
}

resource "aws_api_gateway_rest_api" "this" {
  name        = "${var.prefijo}-api-control"
  description = "API de control de archivos de ingesta"
  endpoint_configuration {
    types = ["REGIONAL"]
  }
  tags = var.tags

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_api_gateway_resource" "ruta" {
  for_each    = local.rutas
  rest_api_id = aws_api_gateway_rest_api.this.id
  parent_id   = aws_api_gateway_rest_api.this.root_resource_id
  path_part   = each.key
}

resource "aws_api_gateway_method" "get" {
  for_each      = local.rutas
  rest_api_id   = aws_api_gateway_rest_api.this.id
  resource_id   = aws_api_gateway_resource.ruta[each.key].id
  http_method   = "GET"
  authorization = var.autorizacion
}

resource "aws_api_gateway_integration" "lambda" {
  for_each                = local.rutas
  rest_api_id             = aws_api_gateway_rest_api.this.id
  resource_id             = aws_api_gateway_resource.ruta[each.key].id
  http_method             = aws_api_gateway_method.get[each.key].http_method
  integration_http_method = "POST"
  type                    = "AWS_PROXY"
  uri                     = module.lambda.invoke_arn
}

resource "aws_api_gateway_deployment" "this" {
  rest_api_id = aws_api_gateway_rest_api.this.id

  # Redespliega cuando cambian rutas, métodos o integraciones. Se hashean
  # solo ids y la URI: hashear los objetos completos incluye atributos que
  # cambian en cada lectura y fuerza un redeploy en cada plan.
  triggers = {
    redeploy = sha1(jsonencode([
      [for r in aws_api_gateway_resource.ruta : r.id],
      [for m in aws_api_gateway_method.get : [m.id, m.authorization]],
      [for i in aws_api_gateway_integration.lambda : [i.id, i.uri]],
    ]))
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_api_gateway_stage" "this" {
  rest_api_id   = aws_api_gateway_rest_api.this.id
  deployment_id = aws_api_gateway_deployment.this.id
  stage_name    = var.stage
  tags          = var.tags
}

resource "aws_api_gateway_method_settings" "todas" {
  rest_api_id = aws_api_gateway_rest_api.this.id
  stage_name  = aws_api_gateway_stage.this.stage_name
  method_path = "*/*"
  settings {
    metrics_enabled        = true
    throttling_rate_limit  = var.throttling_rps
    throttling_burst_limit = var.throttling_rps * 2
  }
}

# Solo esta API, este stage y GET pueden invocar la Lambda.
resource "aws_lambda_permission" "apigw" {
  statement_id  = "PermitirApiGatewayGet"
  action        = "lambda:InvokeFunction"
  function_name = module.lambda.nombre
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.this.execution_arn}/${aws_api_gateway_stage.this.stage_name}/GET/*"
}
