resource "kubernetes_namespace_v1" "cdc" {
  metadata {
    name   = local.namespace
    labels = local.common_labels
  }
}

resource "kubernetes_secret_v1" "db" {
  metadata {
    name      = "postgres-credentials"
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
    labels    = local.common_labels
  }

  data = {
    DB_HOST     = local.infra.db_host
    DB_PORT     = tostring(local.infra.db_port)
    DB_NAME     = local.infra.db_name
    DB_USER     = local.db_credentials.username
    DB_PASSWORD = local.db_credentials.password
    DB_SSLMODE  = "require"
  }

  type = "Opaque"
}
