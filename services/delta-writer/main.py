"""Le eventos CDC do Kafka e grava tabelas Delta no S3."""

import logging

import boto3

from src import kafka_source, pipeline, shutdown
from src.models.settings import Settings
from src.validators.settings import ensure_valid

log = logging.getLogger("delta-writer")


def main() -> None:
    logging.basicConfig(format="%(asctime)s %(levelname)s %(message)s")

    settings = Settings()
    ensure_valid(settings)

    logging.getLogger().setLevel(settings.log_level)
    shutdown.listen()

    aws_session = boto3.Session(region_name=settings.aws_region)
    consumer = kafka_source.open_consumer(settings)

    try:
        pipeline.run(settings, consumer, aws_session)
    finally:
        consumer.close()

    log.info("encerrado")


if __name__ == "__main__":
    main()
