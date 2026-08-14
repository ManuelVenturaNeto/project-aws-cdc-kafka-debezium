"""Configuracao do processo, lida do ambiente do container."""

from enum import StrEnum

from pydantic import Field
from pydantic_settings import BaseSettings

MEGABYTE = 1024 * 1024


class LogLevel(StrEnum):
    DEBUG = "DEBUG"
    INFO = "INFO"
    WARNING = "WARNING"
    ERROR = "ERROR"
    CRITICAL = "CRITICAL"


class Settings(BaseSettings):
    delta_s3_uri: str
    aws_region: str
    target_file_size_mb: int = Field(default=128, gt=0)
    vacuum_retention_hours: int = Field(default=168, ge=0)
    log_level: LogLevel = LogLevel.INFO

    @property
    def target_file_size_bytes(self) -> int:
        return self.target_file_size_mb * MEGABYTE
