locals {
  generator_env = [
    { name = "DB_HOST", key = "DB_HOST" },
    { name = "DB_PORT", key = "DB_PORT" },
    { name = "DB_NAME", key = "DB_NAME" },
    { name = "DB_USER", key = "DB_USER" },
    { name = "DB_PASSWORD", key = "DB_PASSWORD" },
    { name = "DB_SSLMODE", key = "DB_SSLMODE" },
  ]

  generators = {
    insert = {
      binary   = "/usr/local/bin/insert"
      replicas = var.generator_load.insert
      interval = var.generator_intervals.insert
    }
    update = {
      binary   = "/usr/local/bin/update"
      replicas = var.generator_load.update
      interval = var.generator_intervals.update
    }
    delete = {
      binary   = "/usr/local/bin/delete"
      replicas = var.generator_load.delete
      interval = var.generator_intervals.delete
    }
  }
}

resource "kubernetes_job_v1" "data_generator_setup" {
  metadata {
    name      = "data-generator-setup"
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
          name    = "setup"
          image   = local.images["data-generator"]
          command = ["/usr/local/bin/setup"]

          dynamic "env" {
            for_each = local.generator_env

            content {
              name = env.value.name

              value_from {
                secret_key_ref {
                  name = kubernetes_secret_v1.db.metadata[0].name
                  key  = env.value.key
                }
              }
            }
          }

          env {
            name  = "DEBEZIUM_PUBLICATION"
            value = var.debezium_publication
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }
      }
    }
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
  }
}

resource "kubernetes_job_v1" "data_generator_seed" {
  metadata {
    name      = "data-generator-seed"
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
          name  = "seed"
          image = local.images["data-generator"]

          command = [
            "/usr/local/bin/seed",
            "-users", tostring(var.seed_users),
            "-movies", tostring(var.seed_movies),
            "-rentals", tostring(var.seed_rentals),
          ]

          dynamic "env" {
            for_each = local.generator_env

            content {
              name = env.value.name

              value_from {
                secret_key_ref {
                  name = kubernetes_secret_v1.db.metadata[0].name
                  key  = env.value.key
                }
              }
            }
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }
      }
    }
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
  }

  depends_on = [kubernetes_job_v1.debezium_connector]
}

resource "kubernetes_deployment_v1" "data_generator" {
  for_each = local.generators

  metadata {
    name      = "data-generator-${each.key}"
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = merge(local.common_labels, { "app.kubernetes.io/name" = "data-generator-${each.key}" })
  }

  spec {
    replicas = each.value.replicas

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "data-generator-${each.key}"
      }
    }

    template {
      metadata {
        labels = merge(local.common_labels, { "app.kubernetes.io/name" = "data-generator-${each.key}" })
      }

      spec {
        container {
          name              = each.key
          image             = local.images["data-generator"]
          image_pull_policy = "Always"

          command = [each.value.binary, "-interval", each.value.interval, "-table", "all"]

          dynamic "env" {
            for_each = local.generator_env

            content {
              name = env.value.name

              value_from {
                secret_key_ref {
                  name = kubernetes_secret_v1.db.metadata[0].name
                  key  = env.value.key
                }
              }
            }
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }
      }
    }
  }

  wait_for_rollout = false

  depends_on = [kubernetes_job_v1.data_generator_seed]
}
