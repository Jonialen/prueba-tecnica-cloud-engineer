# ============================================================================
#  Composición del entorno local.
#  Buckets, tabla de control, Lambda `salud`, ingesta (S3 -> SQS -> Lambda),
#  API de control y observabilidad.
# ============================================================================
locals {
  prefijo = "inv-${var.entorno}"
  tags = {
    proyecto = "inventario-optimo"
    entorno  = var.entorno
    gestion  = "terraform"
  }
  raiz_servicios = "${path.module}/../../../services"
}

module "bucket_landing" {
  source = "../../modules/s3_bucket"
  nombre = "${local.prefijo}-landing"
  # Entorno efímero: `make destroy-local` debe poder borrar buckets con objetos.
  force_destroy = true
}

module "bucket_curado" {
  source        = "../../modules/s3_bucket"
  nombre        = "${local.prefijo}-curado"
  force_destroy = true
}

module "tabla_control" {
  source   = "../../modules/dynamodb_table"
  nombre   = "${local.prefijo}-control-archivos"
  hash_key = "pk"
  gsi = {
    nombre    = "por_fecha"
    hash_key  = "fecha"
    range_key = "pk"
  }
}

module "lambda_salud" {
  source     = "../../modules/lambda_function"
  nombre     = "${local.prefijo}-salud"
  source_dir = "${local.raiz_servicios}/salud"
  variables_entorno = {
    ENTORNO = var.entorno
  }
}

module "ingesta" {
  source               = "../../modules/ingesta"
  prefijo              = local.prefijo
  source_dir           = "${local.raiz_servicios}/ingesta"
  bucket_landing_id    = module.bucket_landing.id
  bucket_landing_arn   = module.bucket_landing.arn
  bucket_curado_id     = module.bucket_curado.id
  bucket_curado_arn    = module.bucket_curado.arn
  tabla_control_nombre = module.tabla_control.nombre
  tabla_control_arn    = module.tabla_control.arn
  tags                 = local.tags
}

module "api" {
  source               = "../../modules/api"
  prefijo              = local.prefijo
  source_dir           = "${local.raiz_servicios}/api_archivos"
  tabla_control_nombre = module.tabla_control.nombre
  tabla_control_arn    = module.tabla_control.arn
  tags                 = local.tags
}

module "observabilidad" {
  source            = "../../modules/observabilidad"
  prefijo           = local.prefijo
  cola_nombre       = module.ingesta.cola_nombre
  dlq_nombre        = module.ingesta.dlq_nombre
  log_group_ingesta = module.ingesta.log_group
  lambdas           = [module.lambda_salud.nombre, module.ingesta.lambda_nombre, module.api.lambda_nombre]
  api_nombre        = module.api.nombre
  api_stage         = module.api.stage
  tags              = local.tags
}
