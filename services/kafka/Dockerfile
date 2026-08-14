FROM apache/kafka:4.1.0

USER root
RUN mkdir -p /var/lib/kafka/data && chown -R appuser:appuser /var/lib/kafka
USER appuser

EXPOSE 9092 9093
