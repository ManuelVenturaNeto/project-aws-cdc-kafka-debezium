resource "kubernetes_service_v1" "kafka" {
  metadata {
    name      = local.kafka_service
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = merge(local.common_labels, { "app.kubernetes.io/name" = "kafka" })
  }

  spec {
    cluster_ip                  = "None"
    publish_not_ready_addresses = true

    selector = {
      "app.kubernetes.io/name" = "kafka"
    }

    port {
      name        = "client"
      port        = 9092
      target_port = 9092
    }

    port {
      name        = "controller"
      port        = 9093
      target_port = 9093
    }
  }
}

resource "kubernetes_stateful_set_v1" "kafka" {
  metadata {
    name      = "kafka"
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = merge(local.common_labels, { "app.kubernetes.io/name" = "kafka" })
  }

  spec {
    service_name          = kubernetes_service_v1.kafka.metadata[0].name
    replicas              = 1
    pod_management_policy = "OrderedReady"

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "kafka"
      }
    }

    persistent_volume_claim_retention_policy {
      when_deleted = "Delete"
      when_scaled  = "Retain"
    }

    template {
      metadata {
        labels = merge(local.common_labels, { "app.kubernetes.io/name" = "kafka" })
      }

      spec {
        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                dynamic "match_expressions" {
                  for_each = local.infra.node_labels

                  content {
                    key      = match_expressions.key
                    operator = "In"
                    values   = [match_expressions.value]
                  }
                }
              }
            }
          }
        }

        security_context {
          fs_group = 1000
        }

        container {
          name              = "kafka"
          image             = local.images["kafka"]
          image_pull_policy = "Always"

          port {
            name           = "client"
            container_port = 9092
          }

          port {
            name           = "controller"
            container_port = 9093
          }

          env {
            name  = "CLUSTER_ID"
            value = var.kafka_cluster_id
          }

          env {
            name  = "KAFKA_NODE_ID"
            value = "0"
          }

          env {
            name  = "KAFKA_PROCESS_ROLES"
            value = "broker,controller"
          }

          env {
            name  = "KAFKA_CONTROLLER_QUORUM_VOTERS"
            value = "0@${local.kafka_pod_dns}:9093"
          }

          env {
            name  = "KAFKA_LISTENERS"
            value = "PLAINTEXT://:9092,CONTROLLER://:9093"
          }

          env {
            name  = "KAFKA_ADVERTISED_LISTENERS"
            value = "PLAINTEXT://${local.kafka_pod_dns}:9092"
          }

          env {
            name  = "KAFKA_LISTENER_SECURITY_PROTOCOL_MAP"
            value = "CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT"
          }

          env {
            name  = "KAFKA_CONTROLLER_LISTENER_NAMES"
            value = "CONTROLLER"
          }

          env {
            name  = "KAFKA_INTER_BROKER_LISTENER_NAME"
            value = "PLAINTEXT"
          }

          env {
            name  = "KAFKA_LOG_DIRS"
            value = "/var/lib/kafka/data/logs"
          }

          env {
            name  = "KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR"
            value = "1"
          }

          env {
            name  = "KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR"
            value = "1"
          }

          env {
            name  = "KAFKA_TRANSACTION_STATE_LOG_MIN_ISR"
            value = "1"
          }

          env {
            name  = "KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS"
            value = "0"
          }

          env {
            name  = "KAFKA_AUTO_CREATE_TOPICS_ENABLE"
            value = "true"
          }

          env {
            name  = "KAFKA_LOG_RETENTION_HOURS"
            value = tostring(var.kafka_retention_hours)
          }

          env {
            name  = "KAFKA_LOG_RETENTION_BYTES"
            value = tostring(var.kafka_retention_bytes)
          }

          env {
            name  = "KAFKA_HEAP_OPTS"
            value = "-Xmx1G -Xms1G"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/lib/kafka/data"
          }

          readiness_probe {
            tcp_socket {
              port = 9092
            }

            initial_delay_seconds = 20
            period_seconds        = 10
            failure_threshold     = 12
          }

          liveness_probe {
            tcp_socket {
              port = 9092
            }

            initial_delay_seconds = 60
            period_seconds        = 20
            failure_threshold     = 6
          }

          resources {
            requests = {
              cpu    = "300m"
              memory = "1536Mi"
            }
            limits = {
              memory = "2Gi"
            }
          }
        }

        termination_grace_period_seconds = 60
      }
    }

    volume_claim_template {
      metadata {
        name = "data"
      }

      spec {
        access_modes       = ["ReadWriteOnce"]
        storage_class_name = kubernetes_storage_class_v1.gp3.metadata[0].name

        resources {
          requests = {
            storage = var.kafka_storage_size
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
}
