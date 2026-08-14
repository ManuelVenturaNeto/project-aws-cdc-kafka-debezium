data "terraform_remote_state" "infra" {
  backend = "local"

  config = {
    path = var.infra_state_path
  }
}

data "terraform_remote_state" "images" {
  backend = "local"

  config = {
    path = var.images_state_path
  }
}

data "aws_secretsmanager_secret_version" "db" {
  secret_id = local.infra.db_master_secret_arn
}

locals {
  infra  = data.terraform_remote_state.infra.outputs
  images = data.terraform_remote_state.images.outputs.image_references

  db_credentials = jsondecode(data.aws_secretsmanager_secret_version.db.secret_string)

  namespace = local.infra.cdc_namespace

  kafka_service   = "kafka"
  kafka_bootstrap = "kafka.${local.infra.cdc_namespace}.svc.cluster.local:9092"
  kafka_pod_dns   = "kafka-0.kafka.${local.infra.cdc_namespace}.svc.cluster.local"

  connect_service = "kafka-connect"
  connect_url     = "http://kafka-connect.${local.infra.cdc_namespace}.svc.cluster.local:8083"

  delta_s3_uri = "s3://${local.infra.delta_bucket}/${var.topic_prefix}"

  common_labels = {
    "app.kubernetes.io/part-of"    = "cdc-pipeline"
    "app.kubernetes.io/managed-by" = "terraform"
  }

  debezium_config = {
    "connector.class"                = "io.debezium.connector.postgresql.PostgresConnector"
    "tasks.max"                      = "1"
    "database.hostname"              = local.infra.db_host
    "database.port"                  = tostring(local.infra.db_port)
    "database.user"                  = local.db_credentials.username
    "database.password"              = local.db_credentials.password
    "database.dbname"                = local.infra.db_name
    "topic.prefix"                   = var.topic_prefix
    "plugin.name"                    = "pgoutput"
    "publication.name"               = var.debezium_publication
    "publication.autocreate.mode"    = "disabled"
    "slot.name"                      = var.debezium_slot_name
    "table.include.list"             = join(",", var.source_tables)
    "tombstones.on.delete"           = "true"
    "snapshot.mode"                  = "initial"
    "key.converter"                  = "org.apache.kafka.connect.json.JsonConverter"
    "value.converter"                = "org.apache.kafka.connect.json.JsonConverter"
    "key.converter.schemas.enable"   = "false"
    "value.converter.schemas.enable" = "false"
    "heartbeat.interval.ms"          = "60000"
  }
}
