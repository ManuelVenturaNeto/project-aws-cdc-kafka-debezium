"""Validacao dos valores de configuracao."""

from src.models.settings import Settings


def ensure_valid(settings: Settings) -> None:
    """Interrompe a subida se algum valor nao servir."""
    if not settings.delta_s3_uri.startswith("s3://"):
        raise ValueError(
            f"DELTA_S3_URI deve comecar com s3://, recebido: {settings.delta_s3_uri!r}"
        )
