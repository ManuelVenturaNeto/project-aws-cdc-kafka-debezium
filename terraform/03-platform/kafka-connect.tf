resource "kubernetes_service_v1" "kafka_connect" {
  metadata {
    name      = local.connect_service
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = merge(local.common_labels, { "app.kubernetes.io/name" = "kafka-connect" })
  }

  spec {
    selector = {
      "app.kubernetes.io/name" = "kafka-connect"
    }

    port {
      name        = "rest"
      port        = 8083
      target_port = 8083
    }
  }
}

resource "kubernetes_deployment_v1" "kafka_connect" {
  metadata {
    name      = "kafka-connect"
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = merge(local.common_labels, { "app.kubernetes.io/name" = "kafka-connect" })
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "kafka-connect"
      }
    }

    strategy {
      type = "Recreate"
    }

    template {
      metadata {
        labels = merge(local.common_labels, { "app.kubernetes.io/name" = "kafka-connect" })
      }

      spec {
        container {
          name              = "kafka-connect"
          image             = local.images["kafka-connect"]
          image_pull_policy = "Always"

          port {
            name           = "rest"
            container_port = 8083
          }

          env {
            name  = "BOOTSTRAP_SERVERS"
            value = local.kafka_bootstrap
          }

          env {
            name  = "GROUP_ID"
            value = "cdc-connect"
          }

          env {
            name  = "CONFIG_STORAGE_TOPIC"
            value = "connect-configs"
          }

          env {
            name  = "OFFSET_STORAGE_TOPIC"
            value = "connect-offsets"
          }

          env {
            name  = "STATUS_STORAGE_TOPIC"
            value = "connect-status"
          }

          env {
            name  = "CONFIG_STORAGE_REPLICATION_FACTOR"
            value = "1"
          }

          env {
            name  = "OFFSET_STORAGE_REPLICATION_FACTOR"
            value = "1"
          }

          env {
            name  = "STATUS_STORAGE_REPLICATION_FACTOR"
            value = "1"
          }

          env {
            name  = "KEY_CONVERTER"
            value = "org.apache.kafka.connect.json.JsonConverter"
          }

          env {
            name  = "VALUE_CONVERTER"
            value = "org.apache.kafka.connect.json.JsonConverter"
          }

          env {
            name  = "CONNECT_KEY_CONVERTER_SCHEMAS_ENABLE"
            value = "false"
          }

          env {
            name  = "CONNECT_VALUE_CONVERTER_SCHEMAS_ENABLE"
            value = "false"
          }

          env {
            name  = "KAFKA_HEAP_OPTS"
            value = "-Xmx1G -Xms512M"
          }

          readiness_probe {
            http_get {
              path = "/connectors"
              port = 8083
            }

            initial_delay_seconds = 30
            period_seconds        = 10
            failure_threshold     = 30
          }

          liveness_probe {
            http_get {
              path = "/"
              port = 8083
            }

            initial_delay_seconds = 120
            period_seconds        = 20
            failure_threshold     = 6
          }

          resources {
            requests = {
              cpu    = "300m"
              memory = "1Gi"
            }
            limits = {
              memory = "2Gi"
            }
          }
        }
      }
    }
  }

  wait_for_rollout = true

  timeouts {
    create = "15m"
    update = "15m"
  }

  depends_on = [kubernetes_stateful_set_v1.kafka]
}
