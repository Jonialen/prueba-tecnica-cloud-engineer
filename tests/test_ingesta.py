"""Pruebas de la lógica de ingesta: idempotencia, lote parcial y clasificación."""
import json

from conftest import MUESTRAS
from fakes import FakeS3, FakeTable, evento_s3
import handler
from handler import procesar_lote

LANDING, CURADO = "inv-local-landing", "inv-local-curado"
KEY_0800 = "ventas/intradia/ventas_20260302_0800.csv"


def _mensaje(message_id: str, cuerpo) -> dict:
    body = cuerpo if isinstance(cuerpo, str) else json.dumps(cuerpo)
    return {"messageId": message_id, "body": body}


def test_idempotencia_duplicados_y_reenvio():
    s3, tabla = FakeS3(), FakeTable()
    original = (MUESTRAS / "ventas_20260302_0800.csv").read_bytes()
    corregido = (MUESTRAS / "reenvio" / "ventas_20260302_0800.csv").read_bytes()
    assert original != corregido

    s3.put(LANDING, KEY_0800, original)
    evento = evento_s3(LANDING, KEY_0800)
    # S3 entrega el mismo evento dos veces (at-least-once).
    procesar_lote([_mensaje("m1", evento), _mensaje("m2", evento)], s3, tabla, CURADO)
    assert len(tabla.items) == 1
    assert len(s3.copias) == 1
    estado_tras_primera = (dict(tabla.items), list(s3.copias))

    # Reenvío con contenido idéntico: no cambia nada.
    procesar_lote([_mensaje("m3", evento)], s3, tabla, CURADO)
    assert (dict(tabla.items), list(s3.copias)) == estado_tras_primera

    # Reenvío corregido (mismo nombre, otro contenido): versión nueva, se conserva la anterior.
    s3.put(LANDING, KEY_0800, corregido)
    procesar_lote([_mensaje("m4", evento_s3(LANDING, KEY_0800, etag="otro"))], s3, tabla, CURADO)
    registros = [i for i in tabla.items.values() if i["key"] == KEY_0800]
    assert len(registros) == 2
    assert {r["estado"] for r in registros} == {"PROCESADO"}
    assert len({r["sha256"] for r in registros}) == 2
    assert len(s3.copias) == 2


def test_lote_parcial_y_clasificacion_de_errores():
    s3, tabla = FakeS3(), FakeTable()
    s3.put(LANDING, KEY_0800, (MUESTRAS / "ventas_20260302_0800.csv").read_bytes())
    vacio = "ventas/intradia/ventas_20260302_2000.csv"
    s3.put(LANDING, vacio, b"")
    test_event = json.loads((MUESTRAS / "eventos" / "s3_test_event.json").read_text())

    respuesta = procesar_lote(
        [
            _mensaje("bueno", evento_s3(LANDING, KEY_0800)),
            _mensaje("test-event", test_event),
            _mensaje("vacio", evento_s3(LANDING, vacio)),
            _mensaje("danado", "{esto no es json"),
            _mensaje("sin-records", {"Records": []}),
            _mensaje("transitorio", evento_s3(LANDING, "ventas/intradia/no_existe_20260302_0900.csv")),
        ],
        s3,
        tabla,
        CURADO,
    )

    # Solo se reintentan el mensaje dañado y el error transitorio; los buenos no.
    assert respuesta == {
        "batchItemFailures": [
            {"itemIdentifier": "danado"}, {"itemIdentifier": "sin-records"}, {"itemIdentifier": "transitorio"},
        ]
    }
    estados = {i["key"]: i["estado"] for i in tabla.items.values()}
    assert estados == {KEY_0800: "PROCESADO", vacio: "RECHAZADO"}
    rechazado = next(i for i in tabla.items.values() if i["estado"] == "RECHAZADO")
    assert "vacío" in rechazado["motivo"]
    assert s3.copias == [(CURADO, "ventas/intradia/fecha=2026-03-02/ventas_20260302_0800.csv")]


def test_concurrencia_y_reintento_dejan_una_sola_version_curada(monkeypatch):
    s3, tabla = FakeS3(), FakeTable()
    s3.put(LANDING, KEY_0800, (MUESTRAS / "ventas_20260302_0800.csv").read_bytes())
    evento = evento_s3(LANDING, KEY_0800)
    copiar, respuestas_b = s3.copy_object, []

    def copia_con_entrega_concurrente(**kw):  # B llega mientras A está copiando
        respuestas_b.append(procesar_lote([_mensaje("b", evento)], s3, tabla, CURADO))
        return copiar(**kw)

    s3.copy_object = copia_con_entrega_concurrente
    assert procesar_lote([_mensaje("a", evento)], s3, tabla, CURADO) == {"batchItemFailures": []}
    s3.copy_object = copiar
    assert respuestas_b == [{"batchItemFailures": [{"itemIdentifier": "b"}]}]  # se reintenta
    assert procesar_lote([_mensaje("b", evento)], s3, tabla, CURADO) == {"batchItemFailures": []}
    destino = (CURADO, "ventas/intradia/fecha=2026-03-02/ventas_20260302_0800.csv")
    assert len(s3.versiones[destino]) == 1
    (registro,) = tabla.items.values()
    assert (registro["estado"], registro["curado_version"]) == ("PROCESADO", "v1")

    # Copia exitosa y falla transitoria al registrar: el reintento converge sin otra versión.
    key_1400 = "ventas/intradia/ventas_20260302_1400.csv"
    s3.put(LANDING, key_1400, (MUESTRAS / "ventas_20260302_1400.csv").read_bytes())
    poner, fallas = tabla.put_item, []

    def put_que_falla_una_vez(Item, **kw):
        if Item["estado"] == "PROCESADO" and not fallas:
            fallas.append(Item["pk"])
            raise RuntimeError("DynamoDB no disponible")
        return poner(Item, **kw)

    tabla.put_item = put_que_falla_una_vez
    ev_1400 = evento_s3(LANDING, key_1400)
    assert procesar_lote([_mensaje("c", ev_1400)], s3, tabla, CURADO) == {"batchItemFailures": [{"itemIdentifier": "c"}]}
    monkeypatch.setattr(handler, "_ahora_epoch", lambda: 10**10)  # el reclamo venció
    assert procesar_lote([_mensaje("c", ev_1400)], s3, tabla, CURADO) == {"batchItemFailures": []}
    assert len(s3.versiones[(CURADO, "ventas/intradia/fecha=2026-03-02/ventas_20260302_1400.csv")]) == 1
    assert tabla.items[fallas[0]]["estado"] == "PROCESADO"
