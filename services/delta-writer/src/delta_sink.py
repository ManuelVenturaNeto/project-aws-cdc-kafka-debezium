"""Gravacao das linhas em tabelas Delta no S3."""

import logging

import pyarrow
from boto3.session import Session
from deltalake import write_deltalake

from src.models.change_event import Columns
from src.models.settings import Settings

log = logging.getLogger("delta-writer")


def write_rows(topic: str, rows: list[Columns], settings: Settings, aws_session: Session) -> None:
    uri = f"{settings.delta_s3_uri.rstrip('/')}/{table_name(topic)}"

    write_deltalake(
        uri,
        pyarrow.Table.from_pylist(rows),
        mode="append",
        schema_mode="merge",
        storage_options=storage_options(aws_session, settings.aws_region),
    )
    log.info("gravadas %d linhas em %s", len(rows), uri)


def table_name(topic: str) -> str:
    """cdc.public.users vira cdc_public_users."""
    characters = [character if character.isalnum() else "_" for character in topic]
    return "".join(characters).strip("_")


def storage_options(aws_session: Session, aws_region: str) -> dict[str, str]:
    """Credenciais resolvidas a cada gravacao porque o Pod Identity as renova."""
    credentials = aws_session.get_credentials().get_frozen_credentials()

    options = {
        "AWS_REGION": aws_region,
        "AWS_ACCESS_KEY_ID": credentials.access_key,
        "AWS_SECRET_ACCESS_KEY": credentials.secret_key,
        "AWS_S3_ALLOW_UNSAFE_RENAME": "true",
    }

    if credentials.token:
        options["AWS_SESSION_TOKEN"] = credentials.token

    return options
