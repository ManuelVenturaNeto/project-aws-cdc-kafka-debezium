"""O evento que o Debezium publica no Kafka."""

from enum import StrEnum

from pydantic import BaseModel, ConfigDict, Field, JsonValue

Columns = dict[str, JsonValue]


class Operation(StrEnum):
    CREATE = "c"
    UPDATE = "u"
    DELETE = "d"
    SNAPSHOT_READ = "r"
    TRUNCATE = "t"


class ChangeSource(BaseModel):
    model_config = ConfigDict(extra="ignore", populate_by_name=True)

    table: str | None = None
    log_sequence_number: int | None = Field(default=None, alias="lsn")


class ChangeEvent(BaseModel):
    model_config = ConfigDict(extra="ignore", populate_by_name=True)

    operation: Operation = Field(alias="op")
    before: Columns | None = None
    after: Columns | None = None
    source: ChangeSource = Field(default_factory=ChangeSource)
    occurred_at_ms: int | None = Field(default=None, alias="ts_ms")
