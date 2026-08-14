resource "kubernetes_secret_v1" "debezium_connector" {
  metadata {
    name      = "debezium-connector-config"
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = local.common_labels
  }

  data = {
    "connector.json" = jsonencode(local.debezium_config)
  }

  type = "Opaque"
}

resource "kubernetes_job_v1" "debezium_connector" {
  metadata {
    name      = "debezium-register-${substr(sha1(jsonencode(local.debezium_config)), 0, 8)}"
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = local.common_labels
  }

  spec {
    backoff_limit = 6

    template {
      metadata {
        labels = local.common_labels
      }

      spec {
        restart_policy = "OnFailure"

        container {
          name  = "register"
          image = local.images["kafka-connect"]

          command = ["/bin/sh", "-c"]

          args = [
            <<-EOT
              set -eu

              until curl -sf ${local.connect_url}/connectors > /dev/null; do
                echo "aguardando kafka connect..."
                sleep 5
              done

              curl -sS --fail-with-body \
                -X PUT \
                -H "Content-Type: application/json" \
                --data @/config/connector.json \
                ${local.connect_url}/connectors/${var.debezium_connector_name}/config

              echo
              echo "conector ${var.debezium_connector_name} registrado"
            EOT
          ]

          volume_mount {
            name       = "config"
            mount_path = "/config"
            read_only  = true
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }

        volume {
          name = "config"

          secret {
            secret_name = kubernetes_secret_v1.debezium_connector.metadata[0].name
          }
        }
      }
    }
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
  }

  depends_on = [
    kubernetes_deployment_v1.kafka_connect,
    kubernetes_job_v1.data_generator_setup,
  ]
}
