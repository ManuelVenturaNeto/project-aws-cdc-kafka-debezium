"""Encerramento limpo quando o Kubernetes manda parar."""

import logging
import signal
from types import FrameType

log = logging.getLogger("delta-writer")

_requested = False


def listen() -> None:
    signal.signal(signal.SIGTERM, _request)
    signal.signal(signal.SIGINT, _request)


def requested() -> bool:
    return _requested


def _request(signum: int, frame: FrameType | None) -> None:
    global _requested
    log.info("sinal %s recebido; encerrando apos gravar o lote pendente", signum)
    _requested = True
