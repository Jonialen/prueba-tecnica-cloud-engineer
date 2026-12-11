# Operación

Las alarmas viven en `infra/modules/observabilidad` y publican en el tópico SNS `inv-<entorno>-alertas`.

## 1. Alertas

Criterio: **solo se alerta lo que requiere que una persona haga algo**. Los reintentos transitorios no alertan: los resuelve la cola, y si no se resuelven terminan en la DLQ, que sí alerta.

| Alarma | Métrica | Umbral y periodo | Por qué ese umbral | A quién llega | Qué se espera que haga |
|---|---|---|---|---|---|
| `ingesta-dlq-con-mensajes` | `AWS/SQS ApproximateNumberOfMessagesVisible` (DLQ) | Máx > 0 en 1 min, 1 periodo | Cada mensaje en la DLQ es un archivo que **no llegó al ETL** tras 5 intentos (~30 min). Cualquier valor mayor a cero es un incidente; no hay ruido aceptable | Guardia de plataforma (SNS → correo/Chat) | Runbook §3 |
| `ingesta-cola-atrasada` | `AWS/SQS ApproximateAgeOfOldestMessage` (principal) | Máx > 900 s durante 3 periodos de 5 min | Los cortes llegan cada 30 min. Si un mensaje lleva más de 15 min, la ingesta está trabada (Lambda limitada, error de permisos) y el siguiente corte se va a encimar. Los 3 periodos evitan falsos positivos por un reintento aislado | Guardia de plataforma | Revisar errores y throttles de la Lambda y los logs de `ingesta`; si es un despliegue, hacer rollback |
| `ingesta-archivo-rechazado` | Metric filter `rechazado` en los logs de `ingesta` → `InventarioOptimo/Ingesta ArchivosRechazados` | Suma ≥ 1 en 5 min | Un rechazo significa que el origen rompió el contrato (archivo vacío, encabezado distinto). **Reintentar no lo arregla**: hay que avisar al origen para que reenvíe | Equipo de datos y dueño del origen | Ver el motivo con `GET /archivos?fecha=...` (campo `motivo`) y pedir el reenvío. El reenvío corregido entra solo, como versión nueva |
| `<lambda>-errores` | `AWS/Lambda Errors` (salud, ingesta, api) | Suma > 0 en 5 min | La ingesta maneja los errores por mensaje: `Errors` solo sube si la **función entera** se cae (import, timeout, memoria). Siempre es un defecto | Guardia de plataforma | Logs de la función; revisar el último despliegue |
| `<lambda>-throttles` | `AWS/Lambda Throttles` | Suma > 0 durante 2 periodos de 5 min | Concurrencia agotada en la cuenta. Dos periodos ignoran picos breves | Guardia de plataforma | Revisar la concurrencia de la cuenta y la `maximum_concurrency` del event source mapping |
| `api-5xx` | `AWS/ApiGateway 5XXError` | Suma ≥ 5 en 5 min | La consola de operación deja de responder. Un 5XX aislado (cold start, timeout puntual) no justifica despertar a nadie | Guardia de plataforma | Logs de `api-archivos` |

Todas usan `treat_missing_data = notBreaching`: sin tráfico no hay alarma.

**Qué decidí no alertar** y por qué:
- **Fallas transitorias por mensaje** (`batchItemFailures`): la cola las reintenta sola. Si se vuelven permanentes, llegan a la DLQ y se alertan una sola vez y con contexto.
- **`4XX` de la API**: son errores del cliente (fecha mal escrita), no de la plataforma.
- **"No llegó el corte esperado"** (frescura): es la alerta de negocio más valiosa, pero depende del horario del origen. Lo haría con una alarma sobre una métrica `ArchivosProcesados` por fuente, usando `treat_missing_data = breaching` dentro de la ventana horaria (o con un chequeo programado de EventBridge que consulte la tabla de control). Quedó fuera de alcance; ver DECISIONES.md.

## 2. Logs

- **Retención**: 30 días para todas las Lambdas. La define el módulo `lambda_function`, que crea el log group de cada función (sin eso, Lambda lo crea con retención infinita). Flow logs de la VPC de prod: 90 días.
- **Qué trae cada línea** para seguir un archivo de punta a punta: la `key` del archivo y la `pk` del registro de control (`<key>#<sha256>`), el estado (`procesado`, `rechazado`, `duplicado ignorado`) y el `messageId` de SQS cuando un mensaje falla. El `request_id` lo agrega el runtime de Lambda.
- **Seguir un archivo**: `GET /archivos?fecha=AAAA-MM-DD` → `pk` → CloudWatch Logs Insights sobre `/aws/lambda/inv-<entorno>-ingesta` con `filter @message like "<key>"`.
- **Mejora siguiente**: logs en JSON (por ejemplo con `aws-lambda-powertools`), para consultar por campo en lugar de por texto.

## 3. Runbook: un archivo está en la DLQ

Llega la alarma `ingesta-dlq-con-mensajes`. Significa que un mensaje falló 5 veces. Por diseño, **no** es un archivo inválido (esos quedan como RECHAZADO y no reintentan). Es un error de plataforma o un mensaje dañado.

1. **Ver qué hay** sin consumirlo (no se borra):
   ```bash
   aws sqs receive-message --queue-url "$DLQ_URL" --max-number-of-messages 10 \
     --visibility-timeout 0 --attribute-names All --message-attribute-names All
   ```
   El `body` es el evento de S3: `Records[].s3.object.key` y `versionId` dicen qué archivo es.
2. **Buscar la causa** en los logs de la ingesta: `falló el mensaje <messageId>` trae el stack trace.
   - `AccessDenied` → un cambio de IAM o de la key policy. Corregir por Terraform.
   - `NoSuchKey` / `NoSuchVersion` → el objeto se borró del landing. Recuperarlo (versionado) o descartar el mensaje si el origen lo retiró a propósito.
   - Throttling o errores 5xx de S3/DynamoDB → transitorio. Pasa directo al paso 3.
   - JSON inválido o sin `Records` → mensaje dañado. Guardarlo como evidencia y borrarlo; no tiene reproceso.
3. **Reprocesar** una vez corregida la causa: devolver los mensajes a la cola principal.
   ```bash
   aws sqs start-message-move-task --source-arn "$DLQ_ARN"   # destino por defecto: la cola de origen
   ```
   **Es seguro**: la ingesta es idempotente (`pk = key#sha256`). Si el archivo ya se había procesado, se ignora.
4. **Verificar**: la DLQ queda en 0, la alarma vuelve a OK y `GET /archivos?fecha=...` muestra el archivo como PROCESADO.

## 4. Runbook: reprocesar un archivo que ya se procesó

**Por qué es seguro**: el registro de control es la única puerta. La llave `key#sha256` hace que reenviar el mismo contenido sea un no-op, así que para forzar un reproceso hay que **retirar el registro de control** de esa versión. La copia en el curado escribe el mismo contenido en el mismo destino y queda como una versión nueva en un bucket versionado: no se pierde nada. El ETL debe cargar de forma idempotente (upsert por llave de negocio), que de todas formas es necesario porque los cortes de ventas son acumulados.

1. **Identificar** el registro: `GET /archivos?fecha=AAAA-MM-DD` → `pk`, `version_landing`.
2. **Respaldar** el registro (la tabla además tiene PITR):
   ```bash
   aws dynamodb get-item --table-name "$TABLA" --key '{"pk":{"S":"<pk>"}}' > respaldo_<fecha>.json
   ```
3. **Retirar** el registro:
   ```bash
   aws dynamodb delete-item --table-name "$TABLA" --key '{"pk":{"S":"<pk>"}}'
   ```
4. **Redisparar** el evento copiando el objeto sobre sí mismo (crea una versión nueva con el mismo contenido y S3 emite `ObjectCreated`):
   ```bash
   aws s3 cp "s3://$LANDING/<key>" "s3://$LANDING/<key>" --metadata-directive REPLACE \
     --metadata reproceso="$(date -u +%FT%TZ)"
   ```
   Si lo que se quiere reprocesar es una versión **anterior**, primero se restaura esa versión como la actual (`aws s3api head-object --bucket "$LANDING" --key "<key>" --version-id <id>` para comprobar que existe **antes** del paso 3, y después `aws s3api copy-object --copy-source "$LANDING/<key>?versionId=<id>" --bucket "$LANDING" --key "<key>"`).
5. **Verificar**: el registro vuelve a aparecer como PROCESADO con un `procesado_en` nuevo, y la cola queda vacía.

Para reprocesar un día completo se repiten los pasos 2 a 4 para cada `pk` de `GET /archivos?fecha=...`.
