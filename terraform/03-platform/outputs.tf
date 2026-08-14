output "namespace" {
  description = "Namespace onde o pipeline CDC roda."
  value       = local.namespace
}

output "kafka_bootstrap" {
  description = "Endereco do Kafka dentro do cluster."
  value       = local.kafka_bootstrap
}

output "connect_url" {
  description = "URL da API REST do Kafka Connect dentro do cluster."
  value       = local.connect_url
}

output "delta_s3_uri" {
  description = "Raiz das tabelas Delta no S3."
  value       = local.delta_s3_uri
}

output "expected_topics" {
  description = "Topicos que o Debezium cria, um por tabela capturada."
  value       = [for table in var.source_tables : "${var.topic_prefix}.${table}"]
}

output "expected_delta_tables" {
  description = "Caminho das tabelas Delta correspondentes."
  value = [
    for table in var.source_tables :
    "${local.delta_s3_uri}/${replace("${var.topic_prefix}.${table}", ".", "_")}"
  ]
}

output "port_forward_commands" {
  description = "Atalhos para inspecionar o pipeline da sua maquina."
  value = {
    kafka_connect     = "kubectl -n ${local.namespace} port-forward svc/${local.connect_service} 8083:8083"
    connector_status  = "kubectl -n ${local.namespace} exec deploy/kafka-connect -- curl -s ${local.connect_url}/connectors/${var.debezium_connector_name}/status"
    list_topics       = "kubectl -n ${local.namespace} exec kafka-0 -- /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --list"
    delta_writer_logs = "kubectl -n ${local.namespace} logs -f deploy/delta-writer"
  }
}

output "start_load_command" {
  description = "Como dar play na carga continua sem reaplicar o Terraform."
  value       = "kubectl -n ${local.namespace} scale deploy/data-generator-insert deploy/data-generator-update deploy/data-generator-delete --replicas=1"
}
