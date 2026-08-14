"""Credenciais para a biblioteca deltalake."""

from boto3.session import Session


def storage_options(aws_session: Session, aws_region: str) -> dict[str, str]:
    """Credenciais resolvidas a cada chamada porque o Pod Identity as renova."""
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
