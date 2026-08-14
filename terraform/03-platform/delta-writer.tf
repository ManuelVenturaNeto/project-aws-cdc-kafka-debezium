resource "kubernetes_service_account_v1" "delta_writer" {
  metadata {
    name      = local.infra.delta_writer_service_account
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = local.common_labels
  }
}

resource "kubernetes_deployment_v1" "delta_writer" {
  metadata {
    name      = "delta-writer"
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = merge(local.common_labels, { "app.kubernetes.io/name" = "delta-writer" })
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "delta-writer"
      }
    }

    strategy {
      type = "Recreate"
    }

    template {
      metadata {
        labels = merge(local.common_labels, { "app.kubernetes.io/name" = "delta-writer" })
      }

      spec {
        service_account_name = kubernetes_service_account_v1.delta_writer.metadata[0].name

        security_context {
          run_as_non_root = true
          run_as_user     = 10001
        }

        container {
          name              = "delta-writer"
          image             = local.images["delta-writer"]
          image_pull_policy = "Always"

          env {
            name  = "KAFKA_BOOTSTRAP_SERVERS"
            value = local.kafka_bootstrap
          }

          env {
            name  = "KAFKA_GROUP_ID"
            value = "delta-writer"
          }

          env {
            name  = "KAFKA_TOPIC_PATTERN"
            value = "^${var.topic_prefix}\\..*"
          }

          env {
            name  = "DELTA_S3_URI"
            value = local.delta_s3_uri
          }

          env {
            name  = "AWS_REGION"
            value = local.infra.region
          }

          env {
            name  = "BATCH_MAX_RECORDS"
            value = tostring(var.delta_writer_batch_records)
          }

          env {
            name  = "BATCH_MAX_SECONDS"
            value = tostring(var.delta_writer_batch_seconds)
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }
        }

        termination_grace_period_seconds = 60
      }
    }
  }

  wait_for_rollout = false

  depends_on = [
    kubernetes_stateful_set_v1.kafka,
    kubernetes_job_v1.debezium_connector,
  ]
}
