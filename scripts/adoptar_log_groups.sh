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

en_estado=$(terraform state list 2>/dev/null || true)

for direccion in "${!GRUPOS[@]}"; do
  grupo="${GRUPOS[$direccion]}"
  grep -qxF "$direccion" <<<"$en_estado" && continue
  existe=$(aws logs describe-log-groups --log-group-name-prefix "$grupo" \
    --query "logGroups[?logGroupName=='$grupo'] | length(@)" --output text)
  if [ "$existe" = "1" ]; then
    echo "adoptando $grupo"
    # Si ya estaba en el estado (lectura anterior incompleta), no es un error.
    if ! salida=$(terraform import -input=false "$direccion" "$grupo" 2>&1 >/dev/null); then
      grep -q "already managed by Terraform" <<<"$salida" || { echo "$salida" >&2; exit 1; }
    else [ -z "$salida" ] || echo "$salida" >&2
    fi
  fi
done
