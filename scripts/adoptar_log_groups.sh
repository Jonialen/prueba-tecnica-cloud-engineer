#!/usr/bin/env bash
# Si una Lambda se invocó antes de que Terraform gestionara su log group,
# Lambda lo creó sola y el apply fallaría con ResourceAlreadyExists. Se adopta
# en el estado (terraform import) conservando sus logs. Idempotente.
# Se ejecuta desde infra/envs/local, después de terraform init.
set -euo pipefail

declare -A GRUPOS=(
  ["module.lambda_salud.aws_cloudwatch_log_group.this"]="/aws/lambda/inv-local-salud"
  ["module.ingesta.module.lambda.aws_cloudwatch_log_group.this"]="/aws/lambda/inv-local-ingesta"
  ["module.api.module.lambda.aws_cloudwatch_log_group.this"]="/aws/lambda/inv-local-api-archivos"
)

for direccion in "${!GRUPOS[@]}"; do
  grupo="${GRUPOS[$direccion]}"
  terraform state show "$direccion" >/dev/null 2>&1 && continue
  existe=$(aws logs describe-log-groups --log-group-name-prefix "$grupo" \
    --query "logGroups[?logGroupName=='$grupo'] | length(@)" --output text)
  if [ "$existe" = "1" ]; then
    echo "adoptando $grupo"
    terraform import -input=false "$direccion" "$grupo" >/dev/null
  fi
done
