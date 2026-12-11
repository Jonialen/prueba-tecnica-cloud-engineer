output "bucket_landing" {
  value = module.bucket_landing.id
}

output "bucket_curado" {
  value = module.bucket_curado.id
}

output "tabla_control" {
  value = module.tabla_control.nombre
}

output "lambda_salud" {
  value = module.lambda_salud.nombre
}

output "cola_url" {
  value = module.ingesta.cola_url
}

output "dlq_url" {
  value = module.ingesta.dlq_url
}

output "api_id" {
  value = module.api.api_id
}

output "api_stage" {
  value = module.api.stage
}

output "api_url" {
  value = module.api.url
}
