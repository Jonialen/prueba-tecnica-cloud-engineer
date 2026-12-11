output "cola_url" {
  value = aws_sqs_queue.principal.id
}

output "cola_arn" {
  value = aws_sqs_queue.principal.arn
}

output "cola_nombre" {
  value = aws_sqs_queue.principal.name
}

output "dlq_url" {
  value = aws_sqs_queue.dlq.id
}

output "dlq_arn" {
  value = aws_sqs_queue.dlq.arn
}

output "dlq_nombre" {
  value = aws_sqs_queue.dlq.name
}

output "lambda_nombre" {
  value = module.lambda.nombre
}

output "log_group" {
  value = module.lambda.log_group
}
