"""Descoberta das tabelas Delta que existem sob o prefixo configurado."""

import logging

from boto3.session import Session
from deltalake import DeltaTable

from src.aws import storage_options
from src.models.settings import Settings

log = logging.getLogger("delta-otimizer")


def split_s3_uri(uri: str) -> tuple[str, str]:
    """`s3://meu-bucket/cdc` vira `("meu-bucket", "cdc/")`."""
    without_scheme = uri.removeprefix("s3://").strip("/")
    bucket, _, prefix = without_scheme.partition("/")

    if not prefix:
        return bucket, ""

    return bucket, f"{prefix}/"


def find_tables(settings: Settings, aws_session: Session) -> list[str]:
    """Lista os URIs das tabelas Delta encontradas sob o prefixo."""
    bucket, prefix = split_s3_uri(settings.delta_s3_uri)
    options = storage_options(aws_session, settings.aws_region)

    client = aws_session.client("s3")
    pages = client.get_paginator("list_objects_v2").paginate(
        Bucket=bucket, Prefix=prefix, Delimiter="/"
    )

    tables = []
    for page in pages:
        for entry in page.get("CommonPrefixes", []):
            uri = f"s3://{bucket}/{entry['Prefix'].rstrip('/')}"

            if DeltaTable.is_deltatable(uri, storage_options=options):
                tables.append(uri)
            else:
                log.debug("ignorando %s: nao e uma tabela Delta", uri)

    return tables
