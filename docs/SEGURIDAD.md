# Revisión de seguridad y operación

## 1. Cómo hice la revisión

1. **Lectura manual primero, por radio de impacto**: módulos compartidos (`s3_bucket`, `lambda_function`, `network`), porque un defecto ahí se replica en cada uso y en ambos entornos; después `envs/prod` y `bootstrap`.
2. Para cada recurso me pregunté *cómo se usa*, no solo cómo está escrito: quién lo puede alcanzar, qué pasa si falla y si se puede recuperar.
3. **checkov** (`make seguridad`) como segunda pasada para encontrar lo que se me pasó, con triage explícito (sección 3).
4. Cada corrección se validó con `terraform validate` en local, prod y bootstrap, y con `make apply-local && make smoke` en LocalStack. Los módulos son compartidos, así que una corrección no puede romper el entorno local.

## 2. Hallazgos

Ordenados por severidad. La severidad combina la probabilidad de explotación con el impacto, en el contexto de este sistema (datos de ventas e inventario, credenciales de la base).

| # | Archivo | Problema | Riesgo concreto | Severidad | Corrección | Commit |
|---|---|---|---|---|---|---|
| 1 | `infra/envs/prod/terraform.tfvars`, `infra/envs/prod/main.tf` | La contraseña maestra de RDS está versionada en texto plano y además se inyecta como `DB_PASSWORD` en las variables de entorno de la Lambda | Cualquiera con acceso de lectura al repo (o a `lambda:GetFunctionConfiguration`, o al estado de Terraform) obtiene la credencial de administrador de la base. Queda en el historial de git para siempre | Crítica | `manage_master_user_password = true`: RDS genera la contraseña, la guarda en Secrets Manager y la rota. La Lambda recibe solo el ARN del secreto, con `secretsmanager:GetSecretValue` acotado a ese secreto | `e886233` |
| 2 | `infra/modules/network/main.tf`, `infra/envs/prod/main.tf` | RDS con `publicly_accessible = true`, SG con `0.0.0.0/0:5432` y subredes de datos con IP pública ruteadas al Internet Gateway | La base queda expuesta a Internet. Combinado con el #1, es una toma total de los datos. Aun sin el #1, queda abierta a fuerza bruta y a CVEs de PostgreSQL | Crítica | Subredes de datos aisladas (tabla de rutas sin salida a Internet, sin IP pública), `publicly_accessible = false`, la base solo acepta tráfico desde un SG `app` dedicado (referencia SG→SG, no rangos de IP) y sin egress. Flow logs de rechazos | `3facc2e`, `de40c9f` |
| 3 | `infra/modules/lambda_function/main.tf` | La política por defecto es `Action: "*"`, `Resource: "*"`, y la usan todas las Lambdas que no pasan una propia (hoy `salud`, en local y en prod) | Una función comprometida (dependencia vulnerable, inyección) es administradora de la cuenta: puede borrar la base, leer secretos o crear usuarios IAM. Es el peor default posible en un módulo compartido | Crítica | El rol solo puede escribir en **su propio** log group. Cualquier permiso adicional se pasa de forma explícita en `politica_json`; si no se pasa, no hay permisos extra | `5fb4c64` |
| 4 | `infra/modules/s3_bucket/main.tf`, `variables.tf` | ACL `public-read` por defecto, sin bloqueo de acceso público, sin cifrado, sin versionado por defecto y `force_destroy = true` | Los CSV de ventas e inventario (datos comerciales) son legibles por cualquiera en Internet. `force_destroy` permite que un `terraform destroy` o un cambio de nombre borre el bucket con sus datos. Sin versionado, un reenvío del origen pisa el archivo anterior sin dejar rastro | Crítica | ACLs deshabilitadas (`BucketOwnerEnforced`), bloqueo de acceso público, SSE (AES256 o KMS si se pasa la CMK), política que exige TLS, versionado por defecto con expiración de versiones anteriores a 90 días, y `force_destroy` opcional (solo local lo activa) | `36d8fc5` |
| 5 | `infra/envs/prod/main.tf` | RDS con `backup_retention_period = 0`, `skip_final_snapshot = true`, `deletion_protection = false` y `multi_az = false` | No hay forma de cumplir ningún RPO: sin backups no hay PITR, y un `destroy` o un error borra la base sin snapshot. Una caída de la AZ deja el sistema sin base | Alta | Backups de 7 días con PITR, snapshot final, protección contra borrado, Multi-AZ (variable, ver ARQUITECTURA), copia de tags a snapshots, exportación de logs, IAM auth y Performance Insights | `de40c9f` |
| 6 | `infra/envs/prod/main.tf` | `storage_encrypted = false` | Los snapshots y los volúmenes quedan sin cifrar. No se puede cifrar después sin restaurar desde un snapshot (con downtime). Incumple cualquier marco de cumplimiento | Alta | `storage_encrypted = true` | `de40c9f` |
| 7 | `infra/envs/prod/providers.tf`, `infra/bootstrap/main.tf` | Prod usa estado **local**: el bootstrap nunca se conectó. El proveedor no está fijado (`>= 4.0`) | El estado, que contiene datos sensibles, queda en la laptop de alguien y sin lock: dos `apply` concurrentes lo corrompen. Un proveedor mayor nuevo puede cambiar el comportamiento sin que nadie lo decida | Media | Backend S3 con lock en DynamoDB (`-backend-config` para el bucket por cuenta), versiones de Terraform y proveedores fijadas, `default_tags`. Bootstrap: tabla de lock cifrada con PITR y bucket solo TLS | `840ce84` |
| 8 | `infra/modules/lambda_function/main.tf` | Sin log group gestionado: Lambda lo crea solo, con retención **infinita** | Costo que crece sin límite y logs con datos operativos guardados para siempre. Además, la política de logs no se puede acotar a un recurso que Terraform no conoce | Media | `aws_cloudwatch_log_group` en el módulo, con `retencion_logs_dias` (30 por defecto) y CMK opcional | `5fb4c64` |
| 9 | `services/ingesta/handler.py` | Llave de control `key#timestamp`, el lote falla completo y el `s3:TestEvent` tumba la Lambda | Duplica registros en cada reentrega. Un mensaje malo reprocesa los buenos y termina mandando archivos válidos a la DLQ. El TestEvent deja el primer lote en bucle | Alta (operación) | Ver DECISIONES.md #1 y #2 | `907d224` |

## 3. Lo que no corregí

| # | Hallazgo | Por qué no | Cómo lo haría |
|---|---|---|---|
| 1 | Cifrado con CMK propia (KMS) en S3, SQS, DynamoDB y logs | En LocalStack no aporta nada verificable. Los módulos ya aceptan `kms_key_arn` | Una CMK por dominio de datos en prod, con rotación anual, y pasarla a los módulos. La key policy autoriza solo a los roles que leen y escriben |
| 2 | Lambdas de prod dentro de la VPC | El módulo `lambda_function` no tiene `vpc_config` y la Lambda `salud` de prod es un borrador | Agregar `subnet_ids` y `security_group_ids` opcionales al módulo, usar el SG `app` y subredes privadas con VPC endpoints (S3 y DynamoDB gateway, Secrets Manager interface) en lugar de NAT |
| 3 | Rotar la contraseña filtrada y limpiar el historial | Es una acción operativa, no de código | Ver la sección 4 |
| 5 | El tópico SNS usa la llave administrada `alias/aws/sns`: en AWS, CloudWatch no puede publicar en él, así que **la alarma de la DLQ no notificaría** (lo detectó la revisión independiente) | LocalStack de este repo no tiene KMS habilitado, así que no se puede verificar aquí | CMK propia con una key policy que dé `kms:GenerateDataKey*` y `kms:Decrypt` al principal `cloudwatch.amazonaws.com`, pasarla al tópico y verificar la entrega con `aws cloudwatch set-alarm-state` |
| 6 | El metric filter `rechazado` cuenta cualquier línea con esa palabra | Bajo impacto (solo ruido) | Logs JSON y un filtro por campo `{ $.estado = "RECHAZADO" }` |
| 4 | WAF y autenticación en la API | La API de control es interna. Está en el diseño de ARQUITECTURA.md | API privada (endpoint de VPC) o un authorizer IAM/Cognito, más un WAF con rate limit |

### Hallazgos de checkov corregidos en una segunda pasada

| Check | Corrección | Commit |
|---|---|---|
| `CKV2_AWS_12` | El SG por defecto de la VPC queda sin reglas | `0a180a0` |
| `CKV_AWS_130` | Las subredes públicas no asignan IP pública automáticamente | ídem |
| `CKV2_AWS_30` | Parameter group con `log_statement = ddl`, `log_min_duration_statement = 1000` y `log_connections` | ídem |
| `CKV2_AWS_61`, `CKV_AWS_300` | Lifecycle en el bucket de estado: expiración de versiones viejas y de multipart incompletos | ídem |
| `CKV_AWS_237` | `create_before_destroy` en la REST API | commit del módulo api |

### Hallazgos de checkov descartados

Cada uno figura en `.checkov.yaml`. checkov **bloquea** el PR (DECISIONES.md #6), así que omitir un check nuevo exige justificarlo aquí, en el mismo PR.

| Check | Motivo |
|---|---|
| `CKV_AWS_117` (Lambda dentro de VPC) para `ingesta` y `api` | Solo usan S3, SQS y DynamoDB, que son APIs públicas de AWS. Meterlas en la VPC agrega NAT o endpoints, costo y cold starts, sin reducir el riesgo |
| `CKV_AWS_116` (DLQ en la Lambda) para `ingesta` | Su invocación es síncrona desde el event source mapping: la DLQ correcta es la de la **cola**, que ya existe. Una DLQ de función nunca recibiría nada |
| `CKV_AWS_50` (X-Ray) | Valor bajo para un flujo de un solo salto. Los logs estructurados con la `pk` alcanzan para seguir un archivo |
| `CKV_AWS_115` (concurrencia reservada) | La concurrencia de `ingesta` ya está acotada en el event source mapping (`maximum_concurrency`) |
| `CKV_AWS_272` (code signing) | Requiere AWS Signer y un pipeline de firma. Es desproporcionado para el tamaño del equipo; lo cubre el CI con OIDC |
| `CKV_AWS_144` (replicación entre regiones de S3) | Lo decide el RPO regional en ARQUITECTURA.md, no la plantilla del módulo |
| `CKV_AWS_145` / `CKV_AWS_158` / `CKV_AWS_173` (KMS CMK) | Ver "Lo que no corregí" #1 |
| `CKV2_AWS_62` (notificaciones de eventos en S3) | Solo aplica al landing, que ya notifica a SQS |
| `CKV_AWS_18` (access logging de S3) | Se cubre en prod con CloudTrail data events sobre los buckets de datos |
| `CKV_AWS_119` / `CKV_AWS_354` (KMS CMK en DynamoDB y Performance Insights) | Ver "Lo que no corregí" #1 |
| `CKV_AWS_118` (enhanced monitoring de RDS) | Performance Insights y las métricas de CloudWatch alcanzan a esta escala; el monitoreo cada segundo requiere otro rol y tiene costo |
| `CKV_AWS_59` (API sin autenticación) | Está parametrizada (`var.autorizacion`): `NONE` en local y `AWS_IAM` o authorizer en prod. checkov evalúa el valor por defecto |
| `CKV2_AWS_53` (validación de request) | La valida la Lambda: `fecha` con formato `AAAA-MM-DD`, si no devuelve 400 (probado en el smoke) |
| `CKV_AWS_76` / `CKV2_AWS_4` (access y execution logs de API Gateway) | Requieren `aws_api_gateway_account` con un rol de CloudWatch, que es un recurso **único por cuenta y región**: pertenece al baseline de la cuenta, no a este módulo |
| `CKV_AWS_73` (X-Ray en API Gateway) | Mismo criterio que `CKV_AWS_50` |
| `CKV_AWS_120` / `CKV_AWS_225` (caché de API Gateway) | La consola de operación tiene que mostrar el estado actual de la ingesta; además la caché tiene costo por hora |
| `CKV2_AWS_51` (certificado de cliente) | API regional con autenticación IAM: mTLS no aporta |
| `CKV2_AWS_29` (WAF) | Ver "Lo que no corregí" #4 |
| `CKV_AWS_338` (retención de logs ≥ 1 año) | 30 días es una decisión de costo: son logs operativos. La auditoría vive en CloudTrail y en la tabla de control (con PITR) |
| `CKV2_AWS_5` (SG `app` sin adjuntar) | El módulo lo expone como output para que lo usen los workloads que acceden a la base |
| `CKV_AWS_394` (fijar AZ por id) | El módulo toma exactamente 2 AZ con `slice`: una AZ nueva no amplía el conjunto |

## 4. Si esto ya estuviera en producción

La contraseña de la base estuvo en el repositorio (hallazgo #1), y la base era pública (hallazgo #2). Hay que tratarla como **comprometida**. Corregir el código no la des-filtra:

1. **Contener**: rotar la credencial de inmediato (con `manage_master_user_password` la rota RDS) y cerrar el SG. Revisar si hay otros usuarios de la base creados con esa credencial.
2. **Investigar**: revisar los logs de conexión de PostgreSQL (`log_connections`), los Flow Logs y CloudTrail en el periodo de exposición, en busca de conexiones desde IPs que no son nuestras o de lecturas masivas. Hacer lo mismo con los buckets públicos (access logs y CloudTrail data events).
3. **Historial**: eliminar el valor del historial (`git filter-repo`) y forzar un nuevo clone en todos los equipos. Asumir de todas formas que ya se copió: lo que realmente protege es la rotación.
4. **Notificar**: si hubo acceso a datos, escalar a seguridad y a legal según la política de incidentes.
5. **Prevenir**: gitleaks o trufflehog en pre-commit y en CI, y checkov bloqueante para checks de secretos (ver DECISIONES.md #5).
