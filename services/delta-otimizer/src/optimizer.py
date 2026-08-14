"""Compactacao e limpeza de uma tabela Delta."""

import logging

from boto3.session import Session
from deltalake import DeltaTable

from src.aws import storage_options
from src.models.settings import Settings

log = logging.getLogger("delta-otimizer")


def optimize(table_uri: str, settings: Settings, aws_session: Session) -> None:
    """Junta arquivos pequenos e depois apaga os que ficaram orfaos."""
    options = storage_options(aws_session, settings.aws_region)
    table = DeltaTable(table_uri, storage_options=options)

    before = len(table.file_uris())

    compaction = table.optimize.compact(target_size=settings.target_file_size_bytes)

    log.info(
        "%s: %d arquivos viraram %d",
        table_uri,
        compaction["numFilesRemoved"],
        compaction["numFilesAdded"],
    )

    removed = table.vacuum(
        retention_hours=settings.vacuum_retention_hours,
        dry_run=False,
    )

    log.info(
        "%s: %d arquivos ativos antes, %d agora; vacuum apagou %d orfaos",
        table_uri,
        before,
        len(table.file_uris()),
        len(removed),
    )
