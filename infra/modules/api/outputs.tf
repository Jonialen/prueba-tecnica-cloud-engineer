output "api_id" {
  value = aws_api_gateway_rest_api.this.id
}

output "stage" {
  value = aws_api_gateway_stage.this.stage_name
}

output "url" {
  value = aws_api_gateway_stage.this.invoke_url
}

output "lambda_nombre" {
  value = module.lambda.nombre
}

output "log_group" {
  value = module.lambda.log_group
}

output "nombre" {
  value = aws_api_gateway_rest_api.this.name
}
