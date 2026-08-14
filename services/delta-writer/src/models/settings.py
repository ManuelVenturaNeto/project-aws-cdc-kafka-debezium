"""Configuracao do processo, lida do ambiente do container."""

from enum import StrEnum

from pydantic import Field
from pydantic_settings import BaseSettings


class LogLevel(StrEnum):
    DEBUG = "DEBUG"
    INFO = "INFO"
    WARNING = "WARNING"
    ERROR = "ERROR"
    CRITICAL = "CRITICAL"


class OffsetReset(StrEnum):
    EARLIEST = "earliest"
    LATEST = "latest"
    ERROR = "error"


class Settings(BaseSettings):
    kafka_bootstrap_servers: str
    kafka_group_id: str
    kafka_topic_pattern: str
    delta_s3_uri: str
    aws_region: str
    batch_max_records: int = Field(gt=0)
    batch_max_seconds: float = Field(gt=0)

    kafka_auto_offset_reset: OffsetReset = OffsetReset.EARLIEST
    log_level: LogLevel = LogLevel.INFO
