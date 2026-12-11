# ============================================================================
#  Producción. Primer borrador que dejó el equipo anterior.
#  Se usa como base de la revisión de seguridad (sección 3.1) y de la
#  arquitectura objetivo (sección 3.6). Solo validate/plan.
# ============================================================================
locals {
  prefijo = "inv-${var.entorno}"
  tags = {
    proyecto = "inventario-optimo"
    entorno  = var.entorno
  }
}

module "red" {
  source  = "../../modules/network"
  prefijo = local.prefijo
  tags    = local.tags
}

module "bucket_landing" {
  source     = "../../modules/s3_bucket"
  nombre     = "${local.prefijo}-landing"
  versionado = true
  tags       = local.tags
}

module "bucket_curado" {
  source = "../../modules/s3_bucket"
  nombre = "${local.prefijo}-curado"
  tags   = local.tags
}

resource "aws_db_subnet_group" "this" {
  name       = "${local.prefijo}-db"
  subnet_ids = module.red.subredes_datos
  tags       = local.tags
}

# Auditoría de cambios de esquema y queries lentas (> 1 s) en los logs.
resource "aws_db_parameter_group" "postgres" {
  name   = "${local.prefijo}-postgres16"
  family = "postgres16"
  parameter {
    name  = "log_statement"
    value = "ddl"
  }
  parameter {
    name  = "log_min_duration_statement"
    value = "1000"
  }
  parameter {
    name  = "log_connections"
    value = "1"
  }
  # Rechaza conexiones sin TLS.
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
  tags = local.tags
}

resource "aws_db_instance" "postgres" {
  identifier        = "${local.prefijo}-postgres"
  engine            = "postgres"
  engine_version    = "16"
  instance_class    = var.db_clase
  allocated_storage = 50
  db_name           = "inventario_db"
  username          = var.db_usuario
  # RDS genera la contraseña, la guarda en Secrets Manager y la rota.
  # Nunca pasa por Terraform, el estado ni el repositorio.
  manage_master_user_password         = true
  parameter_group_name                = aws_db_parameter_group.postgres.name
  db_subnet_group_name                = aws_db_subnet_group.this.name
  vpc_security_group_ids              = [module.red.sg_db_id]
  publicly_accessible                 = false
  storage_encrypted                   = true
  multi_az                            = var.db_multi_az
  backup_retention_period             = 7
  backup_window                       = "07:00-08:00"
  maintenance_window                  = "sun:08:00-sun:09:00"
  copy_tags_to_snapshot               = true
  deletion_protection                 = true
  skip_final_snapshot                 = false
  final_snapshot_identifier           = "${local.prefijo}-postgres-final"
  auto_minor_version_upgrade          = true
  iam_database_authentication_enabled = true
  performance_insights_enabled        = true
  enabled_cloudwatch_logs_exports     = ["postgresql"]
  tags                                = local.tags
  # Cifrar una instancia existente la REEMPLAZA (base vacía). Migración: copiar
  # un snapshot cifrado, restaurarlo aquí y validar datos antes del corte.
  snapshot_identifier = var.db_snapshot_cifrado

  lifecycle {
    prevent_destroy = true
  }
}

module "lambda_salud" {
  source     = "../../modules/lambda_function"
  nombre     = "${local.prefijo}-salud"
  source_dir = "${path.module}/../../../services/salud"
  # La credencial se lee en tiempo de ejecución desde Secrets Manager; en
  # variables de entorno queda visible para cualquiera con lambda:GetFunction.
  variables_entorno = {
    ENTORNO       = var.entorno
    DB_HOST       = aws_db_instance.postgres.address
    DB_SECRET_ARN = aws_db_instance.postgres.master_user_secret[0].secret_arn
  }
  politica_json = data.aws_iam_policy_document.salud.json
  tags          = local.tags
}

data "aws_iam_policy_document" "salud" {
  statement {
    sid       = "LeerSecretoDeLaBase"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_db_instance.postgres.master_user_secret[0].secret_arn]
  }
}
