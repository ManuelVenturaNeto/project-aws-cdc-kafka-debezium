"""Compacta os arquivos pequenos das tabelas Delta no S3."""

import logging

import boto3

from src import optimizer, table_finder
from src.models.settings import Settings
from src.validators.settings import ensure_valid

log = logging.getLogger("delta-otimizer")


def main() -> None:
    logging.basicConfig(format="%(asctime)s %(levelname)s %(message)s")

    settings = Settings()
    ensure_valid(settings)

    logging.getLogger().setLevel(settings.log_level)

    aws_session = boto3.Session(region_name=settings.aws_region)
    tables = table_finder.find_tables(settings, aws_session)

    log.info("%d tabelas encontradas em %s", len(tables), settings.delta_s3_uri)

    for table_uri in tables:
        optimizer.optimize(table_uri, settings, aws_session)

    log.info("encerrado")


if __name__ == "__main__":
    main()
