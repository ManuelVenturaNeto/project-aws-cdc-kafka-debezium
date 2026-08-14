"""A linha como ela vai para a tabela Delta."""

from enum import StrEnum

from pydantic import BaseModel

from src.models.change_event import ChangeEvent, Columns, Operation


class MetadataColumn(StrEnum):
    OPERATION = "__operation"
    DELETED = "__deleted"
    OCCURRED_AT_MS = "__occurred_at_ms"
    SOURCE_LOG_SEQUENCE_NUMBER = "__source_log_sequence_number"
    SOURCE_TABLE = "__source_table"


class DeltaRow(BaseModel):
    columns: Columns
    operation: Operation
    deleted: bool
    occurred_at_ms: int | None
    source_log_sequence_number: int | None
    source_table: str | None


def row_state(event: ChangeEvent) -> Columns:
    """Estado util da linha. Num delete ele esta em `before`, nao em `after`."""
    if event.operation is Operation.DELETE:
        return event.before or {}

    return event.after or {}


def has_row_state(event: ChangeEvent) -> bool:
    """Um truncate, ou um delete sem `before`, nao tem linha para gravar."""
    return bool(row_state(event))


def build_delta_row(event: ChangeEvent) -> DeltaRow:
    return DeltaRow(
        columns=row_state(event),
        operation=event.operation,
        deleted=event.operation is Operation.DELETE,
        occurred_at_ms=event.occurred_at_ms,
        source_log_sequence_number=event.source.log_sequence_number,
        source_table=event.source.table,
    )


def flatten(row: DeltaRow) -> Columns:
    return {
        **row.columns,
        MetadataColumn.OPERATION: str(row.operation),
        MetadataColumn.DELETED: row.deleted,
        MetadataColumn.OCCURRED_AT_MS: row.occurred_at_ms,
        MetadataColumn.SOURCE_LOG_SEQUENCE_NUMBER: row.source_log_sequence_number,
        MetadataColumn.SOURCE_TABLE: row.source_table,
    }
