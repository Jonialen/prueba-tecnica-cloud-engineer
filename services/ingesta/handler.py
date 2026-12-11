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
# La llave se hace cumplir con put_item + attribute_not_exists(pk).
#
# Clasificación de errores:
#   · ArchivoInvalido (vacío, encabezado roto, prefijo/nombre desconocido):
#     queda RECHAZADO en la tabla y NO se reintenta (reintentar no lo arregla).
#   · cualquier otro error (S3/DynamoDB, mensaje dañado): se reporta en
#     batchItemFailures, se reintenta y tras maxReceiveCount termina en la DLQ.
#   · s3:TestEvent: se ignora.
# ---------------------------------------------------------------------------
PROCESADO, RECHAZADO = "PROCESADO", "RECHAZADO"


def _es_condicion_fallida(error: Exception) -> bool:
    codigo = getattr(error, "response", {}).get("Error", {}).get("Code")
    return codigo == "ConditionalCheckFailedException"


def _registrar(tabla, item: dict) -> bool:
    """Inserta el registro solo si la llave no existe. False si ya existía."""
    try:
        tabla.put_item(Item=item, ConditionExpression="attribute_not_exists(pk)")
        return True
    except Exception as error:  # noqa: BLE001 - se re-lanza si no es la condición
        if _es_condicion_fallida(error):
            return False
        raise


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

    if tabla.get_item(Key={"pk": pk}, ConsistentRead=True).get("Item"):
        logger.info("duplicado ignorado %s", pk)
        return {"pk": pk, "estado": "DUPLICADO"}

    ahora = datetime.now(timezone.utc).isoformat()
    base = {
        "pk": pk, "key": key, "sha256": sha256, "etag": etag,
        "version_landing": version_id or "", "sequencer": sequencer, "procesado_en": ahora,
    }
    try:
        meta = validar_contenido(key, contenido)
    except ArchivoInvalido as error:
        fecha = _FECHA_EN_NOMBRE.search(key)
        item = {**base, "estado": RECHAZADO, "motivo": str(error),
                "fecha": fecha_de(key) if fecha else "sin-fecha"}
        _registrar(tabla, item)
        logger.warning("rechazado %s: %s", key, error)
        return {"pk": pk, "estado": RECHAZADO}

    destino = destino_curado(key, meta["fuente"], meta["fecha"])
    copia = s3.copy_object(CopySource=origen, Bucket=bucket_curado, Key=destino)
    item = {
        **base, **meta, "estado": PROCESADO, "curado_key": destino,
        "curado_version": copia.get("VersionId", ""),
    }
    if _registrar(tabla, item):
        logger.info("procesado %s (%s filas)", key, meta["filas"])
        return {"pk": pk, "estado": PROCESADO}
    # Carrera entre dos entregas concurrentes del mismo evento: la otra ganó.
    # La copia es del mismo contenido al mismo destino, no se pierde nada.
    return {"pk": pk, "estado": "DUPLICADO"}


def procesar_mensaje(body: str, s3, tabla, bucket_curado: str) -> None:
    """Un mensaje de SQS trae un evento de S3 con uno o más Records."""
    evento = json.loads(body)
    if evento.get("Event") == "s3:TestEvent":
        logger.info("s3:TestEvent ignorado")
        return
    for r in evento["Records"]:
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
