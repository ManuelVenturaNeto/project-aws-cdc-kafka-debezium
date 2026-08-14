"""O laco: acumula linhas e grava quando o lote fecha."""

import time

from boto3.session import Session
from confluent_kafka import Consumer, Message

from src import delta_sink, kafka_source, shutdown
from src.models.change_event import Columns
from src.models.settings import Settings

POLL_TIMEOUT_SECONDS = 1.0

PendingRows = dict[str, list[Columns]]


def run(settings: Settings, consumer: Consumer, aws_session: Session) -> None:
    pending: PendingRows = {}
    batch_started_at = time.monotonic()

    while not shutdown.requested():
        message = consumer.poll(POLL_TIMEOUT_SECONDS)

        if message is not None:
            if count_rows(pending) == 0:
                batch_started_at = time.monotonic()
            collect(message, pending)

        if is_closed(pending, batch_started_at, settings):
            flush(pending, consumer, settings, aws_session)

    if count_rows(pending) > 0:
        flush(pending, consumer, settings, aws_session)


def collect(message: Message, pending: PendingRows) -> None:
    row = kafka_source.read_row(message)

    if not row:
        return

    topic = message.topic()
    if topic not in pending:
        pending[topic] = []
    pending[topic].append(row)


def is_closed(pending: PendingRows, batch_started_at: float, settings: Settings) -> bool:
    """Um lote fecha por volume ou por idade, o que vier antes."""
    total = count_rows(pending)

    if total == 0:
        return False

    if total >= settings.batch_max_records:
        return True

    return time.monotonic() - batch_started_at >= settings.batch_max_seconds


def count_rows(pending: PendingRows) -> int:
    return sum(len(rows) for rows in pending.values())


def flush(
    pending: PendingRows, consumer: Consumer, settings: Settings, aws_session: Session
) -> None:
    """Grava no S3 e so entao confirma os offsets, o que da garantia at-least-once."""
    for topic, rows in pending.items():
        delta_sink.write_rows(topic, rows, settings, aws_session)

    pending.clear()
    consumer.commit(asynchronous=False)
