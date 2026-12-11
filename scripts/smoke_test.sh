#!/usr/bin/env bash
# Prueba de humo de punta a punta contra LocalStack (corre en el contenedor tools).
#   1. La Lambda de ejemplo responde.
#   2. Ingesta: subir las muestras DOS veces deja exactamente el mismo estado
#      en la tabla de control y en el bucket curado; el reenvío corregido es
#      una versión nueva; inválidos RECHAZADO; cola principal y DLQ vacías.
#   3. API: /salud 200, /archivos?fecha 200 con los archivos, sin fecha 400.
set -euo pipefail
cd "$(dirname "$0")/.."

TF="terraform -chdir=infra/envs/local"
out () { $TF output -raw "$1"; }
falla () { echo "FALLA: $*" >&2; exit 1; }

echo "== 1. Lambda de ejemplo"
aws lambda invoke --function-name "$(out lambda_salud)" /tmp/salud.json >/dev/null
grep -q '"ok"' /tmp/salud.json && echo "OK salud"

echo "== 2. Ingesta"
TABLA=$(out tabla_control)
CURADO=$(out bucket_curado)
COLA=$(out cola_url)
DLQ=$(out dlq_url)
export BUCKET_LANDING=$(out bucket_landing)

mensajes () {  # visibles + en vuelo
  # --endpoint-url explícito: la awscli v1 no aplica AWS_ENDPOINT_URL a SQS y
  # enrutaría por el host de la URL de la cola.
  aws --endpoint-url "${AWS_ENDPOINT_URL:-http://localstack:4566}" sqs get-queue-attributes --queue-url "$1" \
    --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
    --query 'Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]' \
    --output text | awk '{print $1 + $2}'
}

esperar_cola_vacia () {
  local vacias=0
  for _ in $(seq 1 60); do
    if [ "$(mensajes "$COLA")" = "0" ]; then
      vacias=$((vacias + 1))
      # Varias lecturas seguidas en 0: la métrica es aproximada.
      [ "$vacias" -ge 3 ] && return 0
    else
      vacias=0
    fi
    sleep 2
  done
  falla "la cola principal no se vació"
}

estado () {  # foto canónica de la tabla de control y del bucket curado
  aws dynamodb scan --table-name "$TABLA" --output json \
    | jq -S '[.Items[] | {pk: .pk.S, estado: .estado.S, filas: (.filas.N // null), curado_version: (.curado_version.S // null)}] | sort_by(.pk)'
  aws s3api list-object-versions --bucket "$CURADO" --output json \
    | jq -S '[.Versions // [] | .[] | {Key, VersionId, ETag}] | sort_by(.Key, .VersionId)'
}

bash scripts/subir_muestras.sh >/dev/null
esperar_cola_vacia
estado > /tmp/estado_1.json

bash scripts/subir_muestras.sh >/dev/null
esperar_cola_vacia
estado > /tmp/estado_2.json

diff -u /tmp/estado_1.json /tmp/estado_2.json >/dev/null \
  || { diff -u /tmp/estado_1.json /tmp/estado_2.json; falla "la segunda carga cambió el estado (no es idempotente)"; }
echo "OK dos cargas seguidas dejan el mismo estado"

registros=$(aws dynamodb scan --table-name "$TABLA" --output json)
cuenta () {  # cuenta "<key>" "<estado>"
  echo "$registros" | jq --arg k "$1" --arg e "$2" '[.Items[] | select(.key.S == $k and .estado.S == $e)] | length'
}
[ "$(cuenta ventas/intradia/ventas_20260302_0800.csv PROCESADO)" = 2 ] || falla "el reenvío corregido de las 08:00 no es una versión nueva"
[ "$(cuenta ventas/intradia/ventas_20260302_1400.csv PROCESADO)" = 1 ] || falla "el reenvío idéntico de las 14:00 se duplicó"
[ "$(cuenta inventario/intradia/inventario_20260302_0600.csv PROCESADO)" = 1 ] || falla "inventario"
[ "$(cuenta catalogos/tiendas/catalogo_tiendas_20260301.csv PROCESADO)" = 1 ] || falla "catálogo"
[ "$(cuenta ventas/intradia/ventas_20260302_2000.csv RECHAZADO)" = 1 ] || falla "el archivo vacío no quedó RECHAZADO"
[ "$(cuenta ventas/intradia/ventas_20260303_0800.csv RECHAZADO)" = 1 ] || falla "el encabezado distinto no quedó RECHAZADO"
total=$(echo "$registros" | jq '.Items | length')
[ "$total" = 7 ] || falla "se esperaban 7 registros de control y hay $total"
echo "OK un registro por versión válida; inválidos RECHAZADO"

[ "$(mensajes "$COLA")" = 0 ] || falla "quedaron mensajes en la cola principal"
[ "$(mensajes "$DLQ")" = 0 ] || falla "hay mensajes en la DLQ"
echo "OK cola principal y DLQ vacías"

echo "== 3. API"
BASE="${AWS_ENDPOINT_URL:-http://localstack:4566}/restapis/$(out api_id)/$(out api_stage)/_user_request_"
codigo () { curl -s -o /tmp/api.json -w '%{http_code}' "$BASE$1"; }

[ "$(codigo /salud)" = 200 ] || falla "GET /salud"
echo "OK GET /salud -> 200"
[ "$(codigo '/archivos?fecha=2026-03-02')" = 200 ] || falla "GET /archivos?fecha=2026-03-02"
n=$(jq '.archivos | length' /tmp/api.json)
[ "$n" = 5 ] || falla "se esperaban 5 registros del 2026-03-02 y hay $n"
echo "OK GET /archivos?fecha=2026-03-02 -> 200 con $n registros"
[ "$(codigo /archivos)" = 400 ] || falla "GET /archivos sin fecha"
echo "OK GET /archivos sin fecha -> 400"

echo "== smoke OK"
