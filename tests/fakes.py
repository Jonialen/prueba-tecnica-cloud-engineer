"""Dobles de prueba mínimos de S3 y DynamoDB, sin red ni credenciales.

Puedes extenderlos o reemplazarlos por `moto` si lo prefieres. Imitan solo lo
que usa la Lambda de ingesta.
"""
from __future__ import annotations

import io


class ConditionalCheckFailed(Exception):
    """Imita el ClientError de botocore con código ConditionalCheckFailedException."""

    def __init__(self) -> None:
        super().__init__("The conditional request failed")
        self.response = {"Error": {"Code": "ConditionalCheckFailedException"}}


class NotFound(Exception):
    """Imita el ClientError 404 de head_object."""

    def __init__(self) -> None:
        super().__init__("Not Found")
        self.response = {"Error": {"Code": "404"}}


class FakeS3:
    def __init__(self) -> None:
        self.objetos: dict[tuple[str, str], bytes] = {}
        self.copias: list[tuple[str, str]] = []
        self.versiones: dict[tuple[str, str], list[dict]] = {}

    def put(self, bucket: str, key: str, contenido: bytes) -> None:
        self.objetos[(bucket, key)] = contenido

    def get_object(self, Bucket: str, Key: str, **_) -> dict:
        return {"Body": io.BytesIO(self.objetos[(Bucket, Key)])}

    def copy_object(self, CopySource: dict, Bucket: str, Key: str, Metadata: dict | None = None, **_) -> dict:
        self.objetos[(Bucket, Key)] = self.objetos[(CopySource["Bucket"], CopySource["Key"])]
        self.copias.append((Bucket, Key))
        versiones = self.versiones.setdefault((Bucket, Key), [])
        versiones.append({"VersionId": f"v{len(versiones) + 1}", "Metadata": dict(Metadata or {})})
        return {"VersionId": versiones[-1]["VersionId"]}

    def head_object(self, Bucket: str, Key: str, **_) -> dict:
        if (Bucket, Key) not in self.versiones:
            raise NotFound()
        return self.versiones[(Bucket, Key)][-1]


class FakeTable:
    """Soporta las condiciones que usa la ingesta en put_item."""

    def __init__(self) -> None:
        self.items: dict[str, dict] = {}

    def put_item(self, Item: dict, ConditionExpression: str | None = None,
                 ExpressionAttributeValues: dict | None = None, **_) -> dict:
        actual, v = self.items.get(Item["pk"]), ExpressionAttributeValues or {}
        if ConditionExpression == "attribute_not_exists(pk)":
            cumple = actual is None
        elif ConditionExpression and ConditionExpression.startswith("attribute_not_exists(pk) OR"):
            cumple = actual is None or (actual["estado"] == v[":p"] and actual["lease_hasta"] < v[":t"])
        elif ConditionExpression == "estado = :p":
            cumple = actual is not None and actual["estado"] == v[":p"]
        else:
            cumple = ConditionExpression is None
        if not cumple:
            raise ConditionalCheckFailed()
        self.items[Item["pk"]] = dict(Item)
        return {}

    def get_item(self, Key: dict, **_) -> dict:
        item = self.items.get(Key["pk"])
        return {"Item": item} if item else {}


def evento_s3(bucket: str, key: str, etag: str = "abc123") -> dict:
    return {
        "Records": [
            {
                "eventSource": "aws:s3",
                "eventName": "ObjectCreated:Put",
                "s3": {"bucket": {"name": bucket}, "object": {"key": key, "eTag": etag, "size": 1}},
            }
        ]
    }
