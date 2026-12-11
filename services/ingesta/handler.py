"""Lambda de ingesta: valida los archivos que el proceso externo deposita en
el bucket *landing* y los publica en el bucket *curado*.

Flujo esperado:  S3 (landing) --evento--> SQS --lote--> esta Lambda
                 --> copia a S3 (curado) + registro en DynamoDB (control)

El ETL (Prefect, fuera de esta prueba) solo lee archivos del bucket curado
cuyo registro de control esté en estado PROCESADO.

Idempotencia, fallas parciales del lote y clasificación de errores: ver el
bloque "Integración con AWS" y DECISIONES.md.
"""
from __future__ import annotations

import csv
import hashlib
import io
import json
import logging
import os
import re
import time
import urllib.parse
from datetime import datetime, timezone

logger = logging.getLogger()
logger.setLevel(os.getenv("LOG_LEVEL", "INFO"))

# Encabezados esperados por prefijo del landing. Deben coincidir exactamente
# (ignorando mayúsculas y espacios) con la primera fila del archivo.
ESQUEMAS: dict[str, list[str]] = {
    "ventas/intradia/": [
        "id_transaccion", "linea", "fecha_hora", "codigo_tienda", "codigo_articulo",
        "unidades", "precio_unitario", "descuento", "costo_unitario", "estado",
        "canal", "id_cajero", "fecha_actualizacion",
    ],
    "inventario/intradia/": [
        "fecha_snapshot", "hora_snapshot", "codigo_tienda", "codigo_articulo",
        "unidades_disponibles", "unidades_transito", "unidades_comprometidas",
        "costo_promedio", "ubicacion", "fecha_actualizacion",
    ],
    "catalogos/tiendas/": [
        "codigo_tienda", "nombre_tienda", "departamento", "region", "formato",
        "es_centro_distribucion", "activa_modelo", "metros_cuadrados", "fecha_apertura",
    ],
    "catalogos/articulos/": [
        "codigo_articulo", "descripcion", "codigo_categoria", "categoria", "subcategoria",
        "marca", "unidad_medida", "costo_estandar", "precio_lista", "en_modelo", "activo",
    ],
}

_FECHA_EN_NOMBRE = re.compile(r"_(\d{8})(?:_\d{4})?\.csv$")


class ArchivoInvalido(Exception):
    """El archivo no cumple el contrato (encabezado, vacío, prefijo desconocido)."""


# ---------------------------------------------------------------------------
# Lógica pura: IMPLEMENTADA y probada en tests/test_validacion.py
# ---------------------------------------------------------------------------
def fuente_de(key: str) -> str:
    for prefijo in ESQUEMAS:
        if key.startswith(prefijo):
            return prefijo
    raise ArchivoInvalido(f"prefijo no reconocido: {key}")


def fecha_de(key: str) -> str:
    m = _FECHA_EN_NOMBRE.search(key)
    if not m:
        raise ArchivoInvalido(f"el nombre no trae fecha AAAAMMDD: {key}")
    d = m.group(1)
    return f"{d[0:4]}-{d[4:6]}-{d[6:8]}"


def validar_contenido(key: str, contenido: bytes) -> dict:
    """Valida encabezado y cuenta filas. Devuelve metadatos del archivo."""
    prefijo = fuente_de(key)
    if not contenido.strip():
        raise ArchivoInvalido("archivo vacío")

    texto = contenido.decode("utf-8-sig")
    lector = csv.reader(io.StringIO(texto))
    encabezado = [c.strip().lower() for c in next(lector)]
    esperado = ESQUEMAS[prefijo]
    if encabezado != esperado:
        faltan = sorted(set(esperado) - set(encabezado))
        sobran = sorted(set(encabezado) - set(esperado))
        raise ArchivoInvalido(f"encabezado distinto; faltan={faltan} sobran={sobran}")

    filas = sum(1 for fila in lector if any(c.strip() for c in fila))
    if filas == 0:
        raise ArchivoInvalido("solo trae encabezado")

    return {"fuente": prefijo.rstrip("/"), "fecha": fecha_de(key), "filas": filas}


def destino_curado(key: str, fuente: str, fecha: str) -> str:
    nombre = key.rsplit("/", 1)[-1]
    return f"{fuente}/fecha={fecha}/{nombre}"


# ---------------------------------------------------------------------------
# Integración con AWS
#
# Idempotencia: la llave del registro de control es  pk = "<key>#<sha256>".
#   · el mismo evento entregado dos veces  -> mismo pk -> no se duplica nada;
#   · reenvío con contenido idéntico        -> mismo pk -> se ignora;
#   · reenvío corregido (otro contenido)    -> pk nuevo -> versión nueva, la
#     anterior conserva su registro (y su versión en el bucket curado).
# No se usa el eTag: con SSE-KMS o multipart no es un hash del contenido.
# No se usa el versionId: cambia aunque el contenido sea idéntico.
# La llave se hace cumplir con un reclamo condicional (EN_PROCESO con lease):
# entregas concurrentes no copian dos veces, y el curado guarda el sha256 en
# su metadata para que un reintento tras una copia exitosa no vuelva a copiar.
#
# Clasificación de errores:
#   · ArchivoInvalido (vacío, encabezado roto, prefijo/nombre desconocido):
#     queda RECHAZADO en la tabla y NO se reintenta (reintentar no lo arregla).
#   · cualquier otro error (S3/DynamoDB, mensaje dañado): se reporta en
#     batchItemFailures, se reintenta y tras maxReceiveCount termina en la DLQ.
#   · s3:TestEvent: se ignora.
# ---------------------------------------------------------------------------
PROCESADO, RECHAZADO, EN_PROCESO = "PROCESADO", "RECHAZADO", "EN_PROCESO"
# Más que el timeout de la Lambda (60 s) y menos que el visibility timeout
# (360 s): el reintento de una entrega que murió puede retomar el reclamo.
LEASE_SEGUNDOS = int(os.getenv("LEASE_SEGUNDOS", "300"))


class EnProceso(Exception):
    """Otra entrega del mismo contenido lo está procesando: se reintenta."""


def _ahora_epoch() -> int:
    return int(time.time())


def _codigo_error(error: Exception) -> str | None:
    return getattr(error, "response", {}).get("Error", {}).get("Code")


def _finalizar(tabla, item: dict) -> bool:
    """Cierra el reclamo propio. False si otra entrega ya lo cerró."""
    try:
        tabla.put_item(Item=item, ConditionExpression="estado = :p",
                       ExpressionAttributeValues={":p": EN_PROCESO})
        return True
    except Exception as error:  # noqa: BLE001 - se re-lanza si no es la condición
        if _codigo_error(error) == "ConditionalCheckFailedException":
            return False
        raise


def _version_curada(s3, bucket: str, key: str, sha256: str) -> str | None:
    """VersionId del curado si ya contiene este contenido (copia previa cuyo
    registro falló); None si hay que copiar."""
    try:
        actual = s3.head_object(Bucket=bucket, Key=key)
    except Exception as error:  # noqa: BLE001 - se re-lanza si no es 404
        if _codigo_error(error) in ("404", "NoSuchKey", "NotFound"):
            return None
        raise
    return actual.get("VersionId", "") if actual.get("Metadata", {}).get("sha256") == sha256 else None


def procesar_objeto(
    s3, tabla, bucket: str, key: str, etag: str, bucket_curado: str,
    version_id: str | None = None, sequencer: str = "",
) -> dict:
    # Se lee la versión exacta que disparó el evento: si el origen ya pisó el
    # objeto con un reenvío, leer "el último" procesaría el contenido equivocado.
    origen = {"Bucket": bucket, "Key": key}
    if version_id:
        origen["VersionId"] = version_id
    contenido = s3.get_object(**origen)["Body"].read()
    sha256 = hashlib.sha256(contenido).hexdigest()
    pk = f"{key}#{sha256}"

    existente = tabla.get_item(Key={"pk": pk}, ConsistentRead=True).get("Item")
    if existente and existente.get("estado") != EN_PROCESO:
        logger.info("duplicado ignorado %s", pk)
        return {"pk": pk, "estado": "DUPLICADO"}

    ahora = datetime.now(timezone.utc).isoformat()
    base = {
        "pk": pk, "key": key, "sha256": sha256, "etag": etag,
        "version_landing": version_id or "", "sequencer": sequencer, "procesado_en": ahora,
    }
    # Reclamo atómico: una sola entrega procesa este contenido a la vez. Uno
    # vencido (la entrega anterior murió a mitad de camino) se puede retomar.
    try:
        t = _ahora_epoch()
        tabla.put_item(
            Item={**base, "estado": EN_PROCESO, "lease_hasta": t + LEASE_SEGUNDOS},
            ConditionExpression="attribute_not_exists(pk) OR (estado = :p AND lease_hasta < :t)",
            ExpressionAttributeValues={":p": EN_PROCESO, ":t": t},
        )
    except Exception as error:  # noqa: BLE001
        if _codigo_error(error) == "ConditionalCheckFailedException":
            raise EnProceso(pk) from error
        raise

    try:
        meta = validar_contenido(key, contenido)
    except ArchivoInvalido as error:
        fecha = _FECHA_EN_NOMBRE.search(key)
        _finalizar(tabla, {**base, "estado": RECHAZADO, "motivo": str(error),
                           "fecha": fecha_de(key) if fecha else "sin-fecha"})
        logger.warning("rechazado %s: %s", key, error)
        return {"pk": pk, "estado": RECHAZADO}

    destino = destino_curado(key, meta["fuente"], meta["fecha"])
    version = _version_curada(s3, bucket_curado, destino, sha256)
    if version is None:
        copia = s3.copy_object(CopySource=origen, Bucket=bucket_curado, Key=destino,
                               Metadata={"sha256": sha256}, MetadataDirective="REPLACE")
        version = copia.get("VersionId", "")
    item = {**base, **meta, "estado": PROCESADO, "curado_key": destino, "curado_version": version}
    if _finalizar(tabla, item):
        logger.info("procesado %s (%s filas)", key, meta["filas"])
        return {"pk": pk, "estado": PROCESADO}
    return {"pk": pk, "estado": "DUPLICADO"}


def procesar_mensaje(body: str, s3, tabla, bucket_curado: str) -> None:
    """Un mensaje de SQS trae un evento de S3 con uno o más Records."""
    evento = json.loads(body)
    if evento.get("Event") == "s3:TestEvent":
        logger.info("s3:TestEvent ignorado")
        return
    registros = evento.get("Records")
    if not isinstance(registros, list) or not registros:
        raise ValueError("mensaje sin Records: no es un evento de S3 válido")
    for r in registros:
        obj = r["s3"]["object"]
        procesar_objeto(
            s3, tabla,
            bucket=r["s3"]["bucket"]["name"],
            key=urllib.parse.unquote_plus(obj["key"]),
            etag=obj.get("eTag", ""),
            bucket_curado=bucket_curado,
            version_id=obj.get("versionId"),
            sequencer=obj.get("sequencer", ""),
        )


def procesar_lote(records: list[dict], s3, tabla, bucket_curado: str) -> dict:
    """Procesa cada mensaje por separado y devuelve solo los que fallaron
    (ReportBatchItemFailures): los buenos no vuelven a la cola."""
    fallidos = []
    for mensaje in records:
        try:
            procesar_mensaje(mensaje["body"], s3, tabla, bucket_curado)
        except Exception:  # noqa: BLE001 - se reintenta y termina en la DLQ
            logger.exception("falló el mensaje %s", mensaje.get("messageId"))
            fallidos.append({"itemIdentifier": mensaje["messageId"]})
    return {"batchItemFailures": fallidos}


_clientes: dict = {}


def handler(event, context):  # pragma: no cover - se prueba con LocalStack
    if not _clientes:
        import boto3

        _clientes["s3"] = boto3.client("s3")
        _clientes["tabla"] = boto3.resource("dynamodb").Table(os.environ["TABLA_CONTROL"])
    return procesar_lote(
        event.get("Records", []), _clientes["s3"], _clientes["tabla"], os.environ["BUCKET_CURADO"]
    )
