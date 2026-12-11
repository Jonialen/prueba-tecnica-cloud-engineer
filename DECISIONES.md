# Decisiones y supuestos

## 1. Supuestos

| # | Supuesto | Motivo |
|---|---|---|
| 1 | Dos archivos con el mismo nombre y el mismo contenido son el mismo archivo, aunque se suban en momentos distintos | Es lo que dice el enunciado: "un reenvío con contenido idéntico, no" se procesa |
| 2 | Los archivos son chicos (el mayor de las muestras tiene ~1.000 filas) y se leen completos en memoria | Volumen del caso. Con archivos de cientos de MB habría que calcular el hash por streaming |
| 3 | El ETL consume el curado guiado por la tabla de control (estado `PROCESADO`) y carga de forma idempotente (upsert) | Lo dice el docstring de la ingesta. Los cortes de ventas son acumulados, así que el ETL ya tiene que tolerar recargas |
| 4 | El orden "real" de los cortes lo da el nombre del archivo (`_AAAAMMDD_HHMM`), no el orden de llegada | Los archivos llegan fuera de orden. Para varias versiones del mismo nombre, el `sequencer` de S3 (guardado en el registro) da el orden |
| 5 | El landing está versionado en todos los entornos | La ingesta lee la versión exacta que disparó el evento (`versionId`) |

## 2. Decisiones técnicas

| # | Decisión | Alternativas | Motivo |
|---|---|---|---|
| 1 | **Llave de idempotencia `pk = "<key>#<sha256(contenido)>"`**, aplicada con `put_item` + `ConditionExpression attribute_not_exists(pk)` (y un `get_item` consistente antes, como atajo barato) | `key#timestamp` (la original: duplica en cada reentrega); `key` sola (un reenvío corregido pisaría al anterior); `key#eTag` (el eTag no es un hash del contenido con SSE-KMS ni en multipart); `key#versionId` (cambia aunque el contenido sea idéntico); `sequencer` (es único por evento, no por contenido) | Es la definición literal del requisito: mismo contenido → mismo registro, distinto contenido → versión nueva. La condición en DynamoDB es atómica: dos entregas concurrentes del mismo evento no pueden crear dos registros. Si las dos copian al curado, copian el mismo contenido al mismo destino y no se pierde nada |
| 2 | **`RECHAZADO` sin reintento**: todo `ArchivoInvalido` (archivo vacío, encabezado distinto, solo encabezado, prefijo o nombre sin fecha). Se registra con `motivo` y el mensaje se da por consumido. **Se reintenta hasta la DLQ**: cualquier otro error (S3/DynamoDB no disponible, permisos, objeto inexistente) y los mensajes dañados (JSON inválido, sin `Records`). **Se ignora**: `s3:TestEvent` | Reintentar todo; mandar los inválidos a la DLQ | Reintentar un archivo con el contrato roto no lo arregla: solo gasta intentos y llena la DLQ de ruido, y la DLQ tiene que significar "falla de plataforma". El rechazo queda visible en la API y dispara su propia alarma. Los mensajes dañados van a la DLQ porque no hay un archivo donde registrar el rechazo y alguien tiene que verlos |
| 3 | **Fallas parciales**: cada mensaje se procesa en su propio `try`; la Lambda devuelve `batchItemFailures` con solo los fallidos y el event source mapping tiene `ReportBatchItemFailures` | Hacer fallar el lote completo; borrar los mensajes a mano | Con `ReportBatchItemFailures`, SQS borra los exitosos y solo reintenta los fallidos. Un mensaje malo no reprocesa a los buenos (que de todas formas serían no-op gracias a la idempotencia) |
| 4 | **Lote 10 con ventana de 5 s · Lambda timeout 60 s · visibility timeout 360 s (6×) · `maxReceiveCount` 5 · DLQ 14 días · cola principal 4 días · concurrencia máxima 5** | Lotes grandes; visibility igual al timeout; 3 reintentos | Lote 10: el volumen es bajo (un archivo cada 30 min por fuente), y un lote chico acota cuánto trabajo se reintenta si la función entera se cae. Visibility 6× el timeout: es la recomendación de AWS para event source mappings, cubre los reintentos internos y evita que un mensaje en proceso vuelva a ser visible. 5 recepciones × 6 min ≈ 30 min de tolerancia a una caída transitoria antes de ir a la DLQ: suficiente para un incidente regional breve y menos que el intervalo de los cortes. DLQ 14 días (el máximo): da tiempo de investigar después de un fin de semana largo. Concurrencia 5: acota las carreras entre duplicados y la presión sobre lo que viene después |
| 5 | **Bucket curado ante un reenvío**: el reenvío corregido se copia a la misma ruta (`fuente/fecha=.../nombre.csv`) y la versión anterior queda como versión no actual (curado versionado, con expiración a 90 días). Cada registro de control guarda `curado_key` y `curado_version`, así que cada versión del archivo apunta a su objeto exacto | Incluir el hash en el nombre de destino; no versionar | Se conserva el contrato de rutas que espera el ETL (`fecha=` particionado) y el rastro completo: el registro viejo sigue apuntando a su versión. Con contenido idéntico no se copia nada, así que dos cargas seguidas dejan el bucket igual |
| 6 | **checkov bloquea el PR**, con una lista explícita de excepciones en `.checkov.yaml`, cada una justificada en `docs/SEGURIDAD.md` | Solo reportar (soft-fail) | Un check que solo reporta deja de leerse en una semana. Si bloquea, los hallazgos nuevos (como un bucket público) no llegan a `main`, y el ruido que no aplica se descarta una sola vez, por escrito y en revisión de código. Además se sube el SARIF para verlo en GitHub |
| 7 | Retención de logs dentro del módulo `lambda_function` y no en `observabilidad` | Un `aws_cloudwatch_log_group` por Lambda en observabilidad | Así ninguna Lambda puede existir sin retención (incluida cualquier Lambda futura), y la política de logs se puede acotar al ARN del grupo. Observabilidad solo agrega alarmas |
| 8 | Notificación de S3 solo para los 4 prefijos que la Lambda sabe validar y sufijo `.csv` | Todo el bucket | Lo que no se puede procesar no debe generar trabajo ni costo. Los prefijos se mantienen alineados con `ESQUEMAS` del handler |

## 3. Fuera de alcance

| # | Pendiente | Cómo lo abordaría |
|---|---|---|
| 1 | Alerta de frescura ("no llegó el corte de las 14:00") | Métrica `ArchivosProcesados` por fuente más una alarma `treat_missing_data = breaching` en la ventana horaria del origen, o un chequeo programado de EventBridge contra la tabla de control |
| 2 | CMK propias de KMS | Ver SEGURIDAD.md, "Lo que no corregí" #1 |
| 3 | Lambdas de prod en VPC con endpoints | Ver SEGURIDAD.md #2 y ARQUITECTURA.md |
| 4 | Logs estructurados en JSON | `aws-lambda-powertools` Logger, con `pk` y `key` como campos |
| 5 | Hash por streaming para archivos grandes | Leer el `Body` por bloques y actualizar el sha256 incrementalmente |
| 6 | Autenticación en la API de control | `authorization = "AWS_IAM"` (variable `autorizacion` del módulo) o un authorizer de Cognito en prod |
