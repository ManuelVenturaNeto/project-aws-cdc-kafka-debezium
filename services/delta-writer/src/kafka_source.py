"""Leitura dos eventos CDC publicados pelo Debezium no Kafka."""

import json
import logging

from confluent_kafka import Consumer, KafkaError, Message
from pydantic import ValidationError

from src.models.change_event import ChangeEvent, Columns
from src.models.delta_row import build_delta_row, flatten, has_row_state
from src.models.settings import Settings
from src.validators.change_event import unwrap_schema_envelope

log = logging.getLogger("delta-writer")

NOTHING_TO_WRITE: Columns = {}


def open_consumer(settings: Settings) -> Consumer:
    consumer = Consumer(
        {
            "bootstrap.servers": settings.kafka_bootstrap_servers,
            "group.id": settings.kafka_group_id,
            "auto.offset.reset": str(settings.kafka_auto_offset_reset),
            "enable.auto.commit": False,
        }
    )
    consumer.subscribe([settings.kafka_topic_pattern])

    log.info(
        "consumindo %s de %s; lote fecha em %d linhas ou %.0fs",
        settings.kafka_topic_pattern,
        settings.kafka_bootstrap_servers,
        settings.batch_max_records,
        settings.batch_max_seconds,
    )
    return consumer


def read_row(message: Message) -> Columns:
    """Devolve a linha pronta para gravacao, ou vazio quando nao ha o que gravar."""
    error = message.error()
    if error is not None:
        if error.code() != KafkaError._PARTITION_EOF:
            log.error("erro do kafka: %s", error)
        return NOTHING_TO_WRITE

    value = message.value()
    if not value:
        return NOTHING_TO_WRITE

    try:
        event = ChangeEvent.model_validate(unwrap_schema_envelope(json.loads(value)))
    except (ValidationError, json.JSONDecodeError) as error:
        log.warning("mensagem descartada em %s: %s", message.topic(), error)
        return NOTHING_TO_WRITE

    if not has_row_state(event):
        return NOTHING_TO_WRITE

    return flatten(build_delta_row(event))
