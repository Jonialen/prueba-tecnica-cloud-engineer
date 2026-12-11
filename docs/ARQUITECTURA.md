# Arquitectura de producción

> Diseño de la aplicación completa en AWS (ENUNCIADO.md, sección 3.6). Solo se implementa en parte, en `infra/envs/prod`, que únicamente pasa `terraform validate`.

## 1. Contexto para decidir (entregado)

**La aplicación**

| Componente | Descripción |
|---|---|
| Frontend | SPA estática (React). |
| API | Servicio en contenedor (Python, FastAPI), sin estado. Autenticación propia con JWT y *refresh tokens* hoy; permisos por usuario × módulo. |
| Base de datos | PostgreSQL 16. ~40 GB hoy, crece ~15 GB al año. Contiene costos, márgenes y precios: información confidencial. |
| ETL | Prefect 3 (servidor + worker). Flujos cada 30 min (inventario), 3 veces al día (ventas) y un cierre diario. Cada corrida dura de 1 a 6 minutos. |
| Modelo de IA | Batch nocturno a las 02:00. Hoy tarda ~45 min en una máquina de 8 vCPU y 32 GB. No usa GPU. Lee de PostgreSQL y escribe las instrucciones. |
| Ingesta | Lo que construiste en esta prueba (S3 → SQS → Lambda). |

**El negocio**

- 18 tiendas en Guatemala (3 son centros de distribución). ~60 usuarios internos: compras, operaciones y gerentes de tienda.
- Uso entre las 06:00 y las 22:00, hora de Guatemala. Picos de consulta del dashboard 15 minutos después de cada corte de ventas.
- La empresa usa **Microsoft 365** y quiere que los usuarios entren con su cuenta corporativa.
- **RPO: 15 minutos. RTO: 4 horas** para la base de datos. Si la aplicación cae de noche, nadie la usa; si cae a las 08:15, sí.
- **Presupuesto: USD 1,200 al mes** sumando producción y no producción.
- Equipo: 2 desarrolladores y tú. No hay equipo de guardia 24/7.

**Principio rector:** 3 personas sin guardia ⇒ todo lo que pueda ser administrado por AWS lo es, un solo runtime de contenedores (ECS Fargate) para todo lo que no es Lambda, y nada que requiera parchear sistemas operativos.

**Supuestos** (no están en el contexto; los declaro para poder defenderlos):

- No hay requisito legal de residencia de datos en Guatemala.
- El RPO/RTO aplica a la falla de una AZ o a un error humano (borrado, `UPDATE` sin `WHERE`). Para la pérdida de **toda la región** acepto un RTO peor (ver sección 7).
- 60 usuarios concurrentes como máximo: el pico del dashboard es de decenas de req/s, no de miles.
- La salida del modelo cabe en PostgreSQL (tabla de instrucciones), no hace falta otro almacén.

## 2. Arquitectura propuesta

### 2.1 Diagrama

```mermaid
flowchart LR
    U["Usuarios (60)<br/>Microsoft 365"] -->|login OIDC| ENTRA["Microsoft Entra ID"]
    U -->|HTTPS| CF["CloudFront + WAF"]
    CF --> S3W["S3 privado<br/>SPA React (OAC)"]
    CF -->|/api/*| ALB["ALB (subred pública)"]

    subgraph CUENTA_PROD["Cuenta prod · us-east-1 · VPC 2 AZ"]
        ALB --> API["ECS Fargate<br/>API FastAPI (2 tareas)"]
        subgraph PRIV["Subredes privadas (app)"]
            API
            WK["ECS Fargate<br/>Prefect worker (ECS work pool)"]
            FLOW["Tareas Fargate efímeras<br/>flujos ETL (1-6 min)"]
            IA["Tarea Fargate 8 vCPU/32 GB<br/>modelo IA 02:00"]
        end
        subgraph DATOS["Subredes de datos (sin ruta a Internet)"]
            RDS[("RDS PostgreSQL 16<br/>Multi-AZ, PITR 7 d")]
        end
        API --> RDS
        FLOW --> RDS
        IA --> RDS
        WK -->|RunTask| FLOW
        EB["EventBridge Scheduler 02:00"] --> IA
        PRIV -->|egress| NAT["NAT Gateway (1)"]
        PRIV -.->|gateway endpoints| S3E["S3 / DynamoDB"]

        ORIG["Sistemas de tienda"] -->|PUT CSV| LAND["S3 landing"]
        LAND --> SQS["SQS + DLQ"] --> LING["Lambda ingesta"]
        LING --> CUR["S3 curado"]
        LING --> DDB[("DynamoDB control")]
        APIGW["API Gateway + Lambda<br/>api_archivos"] --> DDB
        FLOW --> CUR
        SM["Secrets Manager<br/>(rotación RDS)"]
    end

    NAT --> PC["Prefect Cloud<br/>(orquestación, solo metadatos)"]
    API -.->|valida JWT (JWKS)| ENTRA
    RDS -.->|réplica de backups automáticos| DR["us-east-2<br/>backups + snapshots"]
```

### 2.2 Dónde corre cada componente

| Componente | Servicio de AWS | Por qué este y no otro | Alternativa descartada |
|---|---|---|---|
| Frontend | S3 privado + CloudFront (OAC) + WAF | SPA estática: cero servidores, ~USD 2/mes, TLS y caché gratis en el borde | Amplify Hosting (otra herramienta más para el equipo); servirla desde el contenedor de la API (acopla despliegues) |
| API (backend FastAPI) | ECS Fargate, 2 tareas (0.5 vCPU / 1 GB) detrás de un ALB, en 2 AZ | Ya es un contenedor sin estado: se despliega tal cual. Pool de conexiones estable contra PostgreSQL. Mismo runtime que el ETL y el modelo: un solo modelo mental | Lambda (adaptar FastAPI, *cold starts* en el pico de las 08:15, tormenta de conexiones a RDS sin RDS Proxy); EKS (plano de control USD 73/mes y un clúster que nadie puede operar de noche); App Runner (menos control de red y otro servicio distinto a ECS) |
| API de control `api_archivos` | API Gateway + Lambda (lo construido en la prueba) | Tráfico mínimo y solo lee DynamoDB: Lambda cuesta centavos y no toca la VPC | Meterla en el contenedor de la API (mezcla dominios sin beneficio) |
| PostgreSQL | RDS for PostgreSQL 16, `db.t4g.medium`, Multi-AZ, gp3 100 GB, PITR 7 días, cifrado, `manage_master_user_password` | 40 GB y 60 usuarios no justifican Aurora. Multi-AZ da failover automático en 1–2 min sin intervención (no hay guardia). PITR cubre el RPO | Aurora PostgreSQL (mínimo ~2× el costo por instancia + I/O, su ventaja es escalar lecturas y failover <30 s, que no necesito); Aurora Serverless v2 (con 2 ACU mínimo para no sufrir en el pico cuesta más que t4g.medium); PostgreSQL en EC2 (parches, backups y failover a mano) |
| Prefect (servidor) | **Prefect Cloud** (SaaS, modelo híbrido) | El servidor de Prefect es estado + UI + scheduler: autogestionarlo es otra base, otro servicio y otra alarma para 3 personas. En el modelo híbrido el código y los datos nunca salen de la VPC; Prefect Cloud solo ve metadatos de corridas | Prefect Server autoalojado en Fargate + esquema en el mismo RDS (más barato en factura, pero si se cae nadie lo ve a las 03:00 y acopla el scheduler a la base de negocio) |
| Prefect (worker) | ECS Fargate: 1 tarea pequeña (0.25 vCPU / 0.5 GB) con un **ECS work pool**; cada corrida se lanza como tarea Fargate efímera (1 vCPU / 2 GB) | Se paga solo el tiempo de corrida (~52 corridas/día × ~5 min). Aislamiento por corrida, imagen versionada en ECR | Worker en EC2 siempre encendido (parches, tamaño fijo para el peor flujo); Lambda (límite de 15 min y librerías de datos pesadas) |
| Modelo de IA nocturno | Tarea ECS Fargate 8 vCPU / 32 GB lanzada por EventBridge Scheduler (o como flujo de Prefect) a las 02:00 | 45 min/noche × 30 = ~22 h/mes: ~USD 11/mes. Misma imagen/pipeline que el resto. Sin GPU no necesita SageMaker | SageMaker Processing (ml.m5.2xlarge, más caro por hora y otro SDK que aprender); AWS Batch (cola + compute environment para *un* job diario: complejidad sin beneficio); EC2 programada (encender/apagar y parchear) |
| Ingesta | S3 landing → SQS (+DLQ) → Lambda → S3 curado + DynamoDB | Ya construido: idempotente, eventos esporádicos, costo ~0 | — |

Orquestación del modelo: lo dejo como flujo de Prefect (`run_deployment` a las 02:00) para tener una sola UI de corridas y reintentos; EventBridge Scheduler queda como respaldo si Prefect Cloud no está disponible.

## 3. Red, cuentas, ambientes y región

### Región

| Decisión | Alternativa | Por qué |
|---|---|---|
| **us-east-1** (N. Virginia) | mx-central-1 (México), us-east-2 (Ohio) | Precios más bajos y todos los servicios disponibles. Latencia Guatemala→Virginia ~60–80 ms: irrelevante para un dashboard interno. México da ~30 ms menos pero con precios más altos y catálogo más corto |
| Región de respaldo **us-east-2** (solo backups) | Ninguna / multi-región activa | Copia de backups y de imágenes ECR para sobrevivir a la pérdida de us-east-1 sin pagar infraestructura duplicada |

### Red (por ambiente)

| Elemento | Diseño | Por qué |
|---|---|---|
| VPC | /16, 2 AZ, tres capas: pública (ALB, NAT), privada app (Fargate), datos (RDS, sin ruta a Internet) | Es lo que ya dejé en `infra/modules/network` (subredes de datos aisladas, SG `app`→`db`, flow logs); solo falta la capa privada app |
| Salida a Internet | **1 NAT Gateway** en prod (~USD 33 + datos); en nonprod una instancia NAT `t4g.nano` (fck-nat, ~USD 4) | El worker necesita salir a Prefect Cloud y la API a Entra ID (JWKS): un NAT es obligatorio. Uno solo y no uno por AZ: ahorra ~USD 33/mes |
| VPC endpoints | **Gateway** S3 y DynamoDB (gratis). Interface solo para Secrets Manager si hace falta auditar | Cada interface endpoint cuesta ~USD 7.3/mes por AZ; los 5 que pide Fargate (ECR api/dkr, logs, secrets, sts) en 2 AZ = ~USD 73, más que el NAT. Con NAT obligatorio no se pagan dos veces |
| Entrada | CloudFront → ALB con SG que solo acepta el *prefix list* de CloudFront y un header secreto; WAF en CloudFront | El ALB no queda abierto a Internet directo; un solo WAF (rate limit + reglas administradas) |
| Base de datos | SG `db` solo desde SG `app`; `publicly_accessible = false` | Ya implementado (SEGURIDAD.md #2) |

### Cuentas (AWS Organizations, sin Control Tower)

| Cuenta | Contenido | Por qué |
|---|---|---|
| management | Facturación, Organizations, SCPs, IAM Identity Center | Nadie despliega cargas aquí: radio de explosión mínimo |
| security-logs | CloudTrail de la organización, AWS Config, GuardDuty y Security Hub como administrador delegado, bucket de logs con Object Lock | Los logs no se pueden borrar desde la cuenta comprometida |
| prod | Todo lo de la sección 2 | Aislamiento de datos confidenciales y de permisos |
| nonprod | Un único ambiente `staging` (dev + QA) | Con 2 desarrolladores, separar dev y staging duplica costo sin beneficio; el desarrollo diario va contra LocalStack (`make apply-local`) |

SCPs mínimas: denegar regiones fuera de us-east-1/us-east-2, denegar salir de la organización, denegar desactivar CloudTrail/GuardDuty, denegar creación de usuarios IAM con access keys. Control Tower descartado: crea más cuentas y guardrails de los que 3 personas van a mantener.

### Ambientes

| Ambiente | Dónde | Diferencias con prod |
|---|---|---|
| local | LocalStack (`infra/envs/local`) | Pruebas de ingesta y smoke |
| staging | cuenta nonprod | RDS single-AZ `db.t4g.small`, 1 tarea de API, modelo de IA con datos reducidos, todo apagado 22:00–06:00 y fines de semana |
| prod | cuenta prod | Lo descrito arriba |

Mismos módulos Terraform, distinto `tfvars`; estado en S3 + lock DynamoDB por cuenta (ya conectado, SEGURIDAD.md #7).

## 4. Identidad, secretos y acceso

- **Acceso de los usuarios finales:** SSO con **Microsoft Entra ID** (OIDC, Authorization Code + PKCE vía MSAL en la SPA). La API valida el token de Entra (firma vía JWKS, `aud`, `iss`, `tid`) y deja de emitir JWT/refresh tokens propios. Los permisos usuario × módulo se mapean desde **grupos/app roles de Entra** (`Compras`, `Operaciones`, `GerenteTienda-<n>`), así altas y bajas las hace TI de la empresa en M365 y un empleado despedido pierde acceso al instante. MFA y acceso condicional los aplica Entra.
  - Descartado **Cognito federado con Entra**: un salto más y un user pool que mantener, sin ganancia (no hay usuarios externos).
- **Acceso del equipo a la consola y a la base de datos:**
  - Humanos: **IAM Identity Center** federado con el mismo Entra ID; *permission sets* `ReadOnly` (por defecto) y `Admin` en prod con sesión de 1 h. **Cero usuarios IAM.**
  - Base de datos: sin bastión ni IP pública. Acceso con **SSM Session Manager** (port forwarding a través de una tarea/instancia mínima) + **IAM database authentication** (ya habilitada en el borrador), rol `lectura` por defecto; el usuario maestro solo para *break-glass*.
  - CI/CD: **GitHub Actions con OIDC** (`deploy-prod.yml`) asumiendo un rol por cuenta, restringido por `repo:` y `environment:prod` con aprobación manual. Sin access keys en GitHub.
- **Identidades de las cargas:** un **task role** por servicio (API, worker, flujo ETL, modelo, ingesta) con mínimo privilegio; el *execution role* solo lee su imagen ECR y sus secretos.
- **Secretos de las aplicaciones y su rotación:**

| Secreto | Dónde | Rotación |
|---|---|---|
| Usuario maestro de RDS | Secrets Manager gestionado por RDS (`manage_master_user_password`) | Automática, 7 días |
| Usuarios de aplicación de PostgreSQL (`api`, `etl`, `modelo`) | Secrets Manager con Lambda de rotación (alternating users) o IAM auth | 30 días |
| API key de Prefect Cloud | Secrets Manager, inyectado al worker como secreto ECS | Manual, 90 días (Prefect no soporta rotación automática) |
| Client ID de Entra | Variable de entorno (no es secreto: flujo PKCE sin client secret) | — |

Cifrado: CMK de KMS por dominio (datos, logs) en prod, como dejé pendiente en SEGURIDAD.md "Lo que no corregí" #1.

## 5. Respaldo y recuperación

| Escenario | Mecanismo | RPO real | RTO real |
|---|---|---|---|
| Falla de instancia o de AZ | RDS Multi-AZ (réplica síncrona) con failover automático; API en 2 AZ detrás del ALB | 0 | 1–2 min, sin intervención |
| Error humano / corrupción de datos | **PITR** (transaction logs a S3 cada ~5 min, retención 7 días) → restaurar a una instancia nueva al minuto anterior al error, validar y repuntar el secreto/endpoint | ≤ 5 min | ~1–2 h (restaurar 40–100 GB ~30–60 min + validación + cambio de endpoint) |
| Borrado de la instancia | `deletion_protection`, snapshot final, snapshots manuales mensuales retenidos 12 meses | último snapshot / PITR si la instancia existe | ~1–2 h |
| Pérdida de la región us-east-1 | **Replicación de backups automáticos** de RDS a us-east-2 (permite PITR allí), réplica de ECR, Terraform parametrizado por región | ~15 min (retraso de la replicación de logs; objetivo, no garantía) | 4–8 h: levantar red + ECS + restaurar con Terraform. **No cumple 4 h garantizado** (ver sección 7) |
| Archivos de ingesta | S3 con versionado (ya implementado) + reproceso idempotente desde landing | 0 | minutos (reenviar a SQS) |
| Tabla de control | DynamoDB con PITR (35 días) | segundos | ~30 min |
| Infraestructura | Todo en Terraform + imágenes en ECR inmutables | — | `terraform apply` ~30 min |

Pruebas, porque un backup no probado no existe:

| Prueba | Frecuencia | Criterio de éxito |
|---|---|---|
| Restaurar PITR de prod a una instancia temporal en nonprod (snapshot compartido) y correr consultas de verificación | Trimestral (automatizable con un flujo de Prefect) | Datos ≤ 15 min de antigüedad y restore + validación < 4 h, medido |
| Failover forzado de Multi-AZ (`reboot --force-failover`) fuera de horario | Semestral | La API se recupera sola en < 5 min |
| *Game day* de región: levantar staging completo en us-east-2 desde los backups replicados | Anual | Documentar el tiempo real y ajustar el runbook en `docs/OPERACION.md` |

Alarmas sin guardia: como nadie mira de noche, las alarmas críticas (RDS caído, DLQ > 0, flujo de las 02:00 fallido) van a un canal de Teams/correo y se revisan a las 06:00; la ventana nocturna no tiene usuarios, así que la recuperación del modelo se hace a primera hora (relanzar la tarea toma 45 min).

## 6. Costo mensual estimado

Precios de lista on-demand en us-east-1, **aproximados** (calculadora de AWS, 730 h/mes). Prefect Cloud depende del plan vigente: verificar antes de comprometerse.

**Producción**

| Componente | Configuración | USD / mes |
|---|---|---|
| RDS PostgreSQL | `db.t4g.medium` Multi-AZ (~USD 0.065/h × 2) | 95 |
| Almacenamiento RDS | gp3 100 GB Multi-AZ + backups sobre el tamaño gratuito | 30 |
| Réplica de backups a us-east-2 | Almacenamiento + transferencia entre regiones | 15 |
| API | 2 tareas Fargate 0.5 vCPU / 1 GB 24×7 (escalar a 1 de 22:00 a 06:00) | 30 |
| ALB | Hora + LCU bajas | 22 |
| Prefect worker | 1 tarea 0.25 vCPU / 0.5 GB 24×7 | 9 |
| Flujos ETL | ~52 corridas/día × ~5 min × 1 vCPU / 2 GB | 7 |
| Modelo de IA | 8 vCPU / 32 GB × 45 min × 30 noches | 11 |
| NAT Gateway | 1 NAT + ~50 GB procesados | 36 |
| Frontend | S3 + CloudFront (tráfico interno mínimo) | 3 |
| WAF | 1 web ACL + reglas administradas + requests | 12 |
| Ingesta + api_archivos | Lambda, SQS, DynamoDB on-demand, API Gateway | 5 |
| ECR, Secrets Manager (~6), KMS (3 CMK) | | 10 |
| CloudWatch | Logs con retención 30 días, métricas, ~15 alarmas, flow logs | 30 |
| **Subtotal prod** | | **~315** |

**Compartido y no producción**

| Componente | Configuración | USD / mes |
|---|---|---|
| Prefect Cloud | Plan de pago para el equipo (aprox., verificar) | 100 |
| Seguridad organización | GuardDuty, Security Hub, Config, CloudTrail org (primer trail gratis) en 3 cuentas | 45 |
| Staging | RDS `db.t4g.small` single-AZ apagado fuera de horario, 1 tarea API, ALB, NAT instance, logs | 75 |
| Soporte AWS | Developer (o Business si se quiere respuesta 24×7 de AWS) | 29 |
| **Subtotal** | | **~250** |

| | USD / mes |
|---|---|
| **Total estimado** | **~565** |
| Presupuesto | 1,200 |
| Margen | ~635 (≈ 53 %) |

El margen es deliberado: cubre el crecimiento de datos (15 GB/año), subir RDS a `db.m7g.large` si el modelo o el pico agotan los créditos de CPU de la `t4g` (~+USD 150), y el error típico de ±30 % de una estimación previa a medir.

**Qué recortaría primero si no alcanza** (en orden, de menor a mayor impacto):

1. Apagar staging fuera de horario y fines de semana (ya incluido) y bajar su RDS a `db.t4g.micro`.
2. **Savings Plan de cómputo** de 1 año para Fargate (~20 %) y **instancia reservada** de RDS de 1 año (~30–35 %): sin cambiar la arquitectura.
3. API a 1 tarea de noche y 2 de día (ya incluido) → 1 tarea fija y aceptar ~1 min de caída en un despliegue o falla de AZ.
4. Prefect Server autoalojado en lugar de Prefect Cloud (−~USD 85, +carga operativa).
5. **Último recurso:** RDS single-AZ en prod (−~USD 50). Rompe el failover automático: una falla de AZ pasa a ser un PITR de ~1–2 h, aún dentro del RTO de 4 h pero con intervención humana.

## 7. Qué sacrifico con este diseño

| Sacrificio | Consecuencia concreta | Por qué lo acepto |
|---|---|---|
| **Una sola región activa** | Si us-east-1 cae, el RTO real es 4–8 h y depende de que alguien ejecute el runbook; el RPO depende del retraso de la replicación de backups. **No cumplo el RTO de 4 h ante una caída regional** | Una réplica *warm* en us-east-2 (RDS cross-region read replica + ECS mínimo) cuesta ~USD 200–250/mes extra y más complejidad de la que 3 personas pueden probar. Las caídas regionales completas son raras; las de AZ y el error humano, que sí cubro, son las frecuentes |
| **Sin active-active ni réplica de lectura** | El pico de las 08:15 lo absorbe una sola instancia `t4g.medium`; si el dashboard crece, la base es el cuello de botella | 60 usuarios. Medir con Performance Insights antes de pagar una réplica |
| **Instancia burstable (`t4g`) para RDS** | Si el modelo y el ETL agotan los créditos de CPU, la base se vuelve lenta justo en horario laboral | Es la mitad de precio que `m7g.large`; dejo la alarma de `CPUCreditBalance` y el escalado es un cambio de `db_clase` con un failover de 1–2 min |
| **Multi-AZ en prod** | ~USD 50/mes que la mayor parte del tiempo no hacen nada | Sin guardia, el failover tiene que ser automático: a las 08:15 nadie puede esperar a que yo restaure |
| **Un solo NAT Gateway** | Si cae su AZ, el worker no llega a Prefect Cloud y la API no puede refrescar las llaves de Entra (cachea JWKS, aguanta horas). El ETL se atrasa hasta que la AZ vuelva o se mueva el NAT | Un segundo NAT cuesta ~USD 33/mes para proteger un ETL que puede ponerse al día en minutos |
| **Dependencia de Prefect Cloud (SaaS)** | Si Prefect Cloud cae o cambia precios, los flujos no se programan. Es un tercero con metadatos de mis corridas | Operar el servidor nosotros es otro sistema crítico sin guardia. Mitigación: EventBridge Scheduler como respaldo del modelo nocturno y los flujos son código portable a Prefect Server |
| **Fargate en lugar de Lambda o EC2** | Pago 24×7 por la API aunque de noche no haya usuarios; arranque de tareas en ~30–60 s (no sirve para picos de segundos) | Sin *cold starts* en el pico ni reescritura de FastAPI; sin parches de SO como en EC2 |
| **Reescribir la autenticación hacia Entra ID** | Trabajo de desarrollo y migración de permisos; dependencia del tenant M365 de la empresa (si Entra cae, nadie entra) | Es lo que pidió el negocio y elimina la gestión de contraseñas y refresh tokens propios, que es superficie de ataque |
| **Un solo ambiente no productivo** | Dev y QA comparten staging; un desarrollador puede romperle el ambiente al otro | Con 2 desarrolladores duplicar ambientes duplica costo; LocalStack cubre el desarrollo diario |
| **Sin guardia 24×7** | Una falla a las 02:00 (modelo, ETL de cierre) se ve a las 06:00; las instrucciones del día pueden salir tarde | El negocio no opera de noche y el modelo se relanza en 45 min; pagar guardia no cabe en el presupuesto |
| **Sin VPC interface endpoints** | El tráfico a ECR, logs y Secrets Manager sale por el NAT (cifrado por TLS, pero sale de la VPC) | ~USD 73/mes de endpoints contra ~USD 2/mes de datos por NAT, cuando el NAT es obligatorio de todas formas |
| **Retención PITR de 7 días** | Un error detectado después de una semana solo se recupera desde el snapshot mensual | Los snapshots manuales mensuales cubren el largo plazo a bajo costo; subir a 35 días es un cambio de variable |

## 8. Qué haría distinto con el doble de presupuesto o con un equipo de guardia

| Con más presupuesto / guardia | Cambio | Qué resuelve |
|---|---|---|
| DR *warm* | Réplica de lectura de RDS cross-region en us-east-2 + servicio ECS con 0 tareas listo para escalar + Route 53 con health checks | RTO regional < 1 h y RPO de segundos |
| Base de datos | Aurora PostgreSQL con una réplica de lectura para el dashboard | Failover < 30 s y separar lecturas del pico de las escrituras del ETL |
| Red | NAT por AZ e interface endpoints para ECR, logs y Secrets Manager | Sin punto único de salida; tráfico a AWS sin salir de la VPC |
| Ambientes | dev y staging separados, staging igual a prod (Multi-AZ) | Probar failover y migraciones en un ambiente idéntico |
| Operación | Con guardia: alarmas a PagerDuty/Opsgenie, runbooks ejecutados de noche, AWS Business Support | El modelo nocturno se recupera antes de las 06:00 |
| Seguridad | CMK por dominio en todo, Macie sobre los buckets, RDS Proxy con IAM auth para todas las cargas | Mejor control y auditoría sobre los datos de costos y márgenes |
