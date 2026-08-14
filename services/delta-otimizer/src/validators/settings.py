"""Validacao dos valores de configuracao."""

from src.models.settings import Settings

MINIMUM_SAFE_RETENTION_HOURS = 168


def ensure_valid(settings: Settings) -> None:
    """Interrompe a subida se algum valor nao servir."""
    if not settings.delta_s3_uri.startswith("s3://"):
        raise ValueError(
            f"DELTA_S3_URI deve comecar com s3://, recebido: {settings.delta_s3_uri!r}"
        )

    if settings.vacuum_retention_hours < MINIMUM_SAFE_RETENTION_HOURS:
        raise ValueError(
            f"VACUUM_RETENTION_HOURS abaixo de {MINIMUM_SAFE_RETENTION_HOURS} apaga arquivos "
            f"que leituras em andamento ainda podem estar usando; "
            f"recebido: {settings.vacuum_retention_hours}"
        )
