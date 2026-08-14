"""Normalizacao da mensagem crua do Kafka antes de virar um ChangeEvent."""

from pydantic import JsonValue


def unwrap_schema_envelope(message: dict[str, JsonValue]) -> dict[str, JsonValue]:
    """Descarta o involucro `{"schema": ..., "payload": ...}`, quando presente."""
    if "schema" not in message or "payload" not in message:
        return message

    payload = message["payload"]

    if not isinstance(payload, dict):
        return message

    return payload
