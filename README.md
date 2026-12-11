# Plataforma cloud — Aplicación de inventario óptimo

Repositorio base de la prueba técnica para **Cloud Engineer (mid level)**.
Enunciado: [`ENUNCIADO.md`](ENUNCIADO.md). Esfuerzo esperado: **≈ 4 horas**.

Todo corre en tu máquina contra **LocalStack**: no necesitas cuenta de AWS y no genera costos.

## Qué se entrega

| Componente | Dónde | Detalle |
|---|---|---|
| Ingesta S3 → SQS → Lambda con DLQ | `infra/modules/ingesta`, `services/ingesta/handler.py` | Idempotente por `key#sha256`, fallas parciales del lote, `RECHAZADO` sin reintento, `s3:TestEvent` ignorado. Ver [DECISIONES.md](DECISIONES.md) |
| API de control | `infra/modules/api` | REST v1 proxy: `GET /salud`, `GET /archivos?fecha=AAAA-MM-DD` |
| Observabilidad | `infra/modules/observabilidad` | SNS más alarmas (DLQ, cola atrasada, rechazos, errores, 5XX). Ver [docs/OPERACION.md](docs/OPERACION.md) |
| Revisión de seguridad | Módulos y `infra/envs/prod` | Hallazgos, correcciones y commits en [docs/SEGURIDAD.md](docs/SEGURIDAD.md) |
| CI/CD | `.github/workflows/ci.yml`, `deploy-prod.yml`, `.checkov.yaml` | fmt, validate, tflint, checkov (bloqueante), pytest, apply y smoke en LocalStack; deploy a prod con OIDC |
| Arquitectura de producción | [docs/ARQUITECTURA.md](docs/ARQUITECTURA.md) | Diseño, costos, RPO/RTO y sacrificios |
| Pruebas | `tests/test_ingesta.py`, `scripts/smoke_test.sh` | Idempotencia y lote parcial; prueba de humo de punta a punta |

## Estructura

```
.
├── ENUNCIADO.md                 # qué se pide
├── DECISIONES.md                # supuestos y decisiones técnicas
├── Makefile                     # atajos (make up, apply-local, test, ...)
├── docker-compose.yml           # LocalStack 4.12 + tools
├── Dockerfile.tools
├── data/muestras/               # archivos de prueba y eventos (ver LEEME.md)
├── docs/
│   ├── SEGURIDAD.md             # hallazgos, severidad, corrección y commit
│   ├── OPERACION.md             # alertas y runbooks
│   └── ARQUITECTURA.md          # arquitectura de producción
├── infra/
│   ├── bootstrap/               # estado remoto (S3 + bloqueo)
│   ├── modules/
│   │   ├── s3_bucket/           # privado, cifrado, versionado (corregido)
│   │   ├── lambda_function/     # rol con mínimo privilegio + log group (corregido)
│   │   ├── dynamodb_table/
│   │   ├── network/             # subredes de datos aisladas (corregido), solo prod
│   │   ├── ingesta/             # S3 -> SQS (+DLQ) -> Lambda
│   │   ├── api/                 # API Gateway REST -> Lambda
│   │   └── observabilidad/      # SNS + alarmas
│   └── envs/
│       ├── local/               # LocalStack: se aplica
│       └── prod/                # AWS real: solo validate
├── services/
│   ├── ingesta/                 # validación, idempotencia, lote parcial
│   ├── api_archivos/            # entregado
│   └── salud/                   # Lambda de ejemplo
├── scripts/
│   ├── subir_muestras.sh        # simula al proceso externo
│   └── smoke_test.sh            # salud + ingesta (dos cargas) + API
├── tests/
├── .checkov.yaml                # excepciones de checkov, justificadas en SEGURIDAD.md
└── .github/workflows/
    ├── ci.yml                   # pruebas, terraform, checkov, LocalStack
    └── deploy-prod.yml          # plan en PR / apply en main con aprobación (OIDC)
```

## Puesta en marcha

Requisitos: Docker (con Compose v2) y `make`. Nada más.

```bash
make up              # levanta LocalStack y construye la imagen de herramientas
make apply-local     # despliega el entorno local
make invocar-salud   # debe responder {"estado": "ok", "entorno": "local"}
make test            # pruebas unitarias
```

Comprobaciones estáticas:

```bash
make fmt
make validate        # local y prod, sin backend
make lint
make seguridad       # checkov
```

Herramientas a mano:

```bash
make shell
aws s3 ls                                   # ya apunta a LocalStack
aws dynamodb scan --table-name inv-local-control-archivos
```

Ingesta y prueba de humo de punta a punta:

```bash
make smoke           # sube las muestras DOS veces y verifica:
                     #  - mismo estado en la tabla de control y en el curado
                     #  - reenvío corregido de las 08:00 = versión nueva
                     #  - vacío y encabezado distinto = RECHAZADO
                     #  - cola principal y DLQ vacías
                     #  - API: /salud 200, /archivos?fecha 200, sin fecha 400
make muestras        # solo sube los archivos de data/muestras al landing
```

Ver qué pasó con los archivos de un día:

```bash
make shell
API=$(terraform -chdir=infra/envs/local output -raw api_id)
curl -s "http://localstack:4566/restapis/$API/v1/_user_request_/archivos?fecha=2026-03-02" | jq
```

Para empezar de cero: `make down && make up && make apply-local`.

## Notas

- La imagen de LocalStack está fijada en **4.12**, la última edición community que arranca sin token. No la cambies.
- En LocalStack, IAM **no se hace cumplir**: que algo funcione no prueba que sus permisos sean correctos.
- LocalStack ejecuta las Lambdas en contenedores hermanos, por eso monta `/var/run/docker.sock`.
- La awscli v1 del contenedor no aplica `AWS_ENDPOINT_URL` a SQS: usa `aws --endpoint-url "$AWS_ENDPOINT_URL" sqs ...`.
- Producción (`infra/envs/prod`) solo se valida. Para un plan real: `terraform init -backend-config="bucket=inv-tfstate-<cuenta>"` (estado creado por `infra/bootstrap`).
