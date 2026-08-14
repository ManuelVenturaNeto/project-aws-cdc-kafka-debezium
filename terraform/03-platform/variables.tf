variable "infra_state_path" {
  description = "Caminho do state da camada 01."
  type        = string
  default     = "../01-infra/terraform.tfstate"
}

variable "images_state_path" {
  description = "Caminho do state da camada 02."
  type        = string
  default     = "../02-images/terraform.tfstate"
}

variable "kafka_storage_size" {
  description = "Tamanho do volume EBS do broker Kafka."
  type        = string
  default     = "20Gi"
}

variable "kafka_retention_bytes" {
  description = "Teto de bytes retidos por particao antes do descarte dos segmentos antigos."
  type        = number
  default     = 5368709120
}

variable "kafka_retention_hours" {
  description = "Horas de retencao das mensagens no Kafka."
  type        = number
  default     = 168
}

variable "kafka_cluster_id" {
  description = "Identificador KRaft do cluster. Precisa ser estavel entre reinicios."
  type        = string
  default     = "cdc-kafka-cluster-0001"
}

variable "topic_prefix" {
  description = "Prefixo dos topicos criados pelo Debezium."
  type        = string
  default     = "cdc"
}

variable "debezium_connector_name" {
  description = "Nome do conector registrado na API do Kafka Connect."
  type        = string
  default     = "postgres-cdc"
}

variable "debezium_publication" {
  description = "Publication do Postgres lida pelo Debezium."
  type        = string
  default     = "dbz_publication"
}

variable "debezium_slot_name" {
  description = "Replication slot criado pelo Debezium no Postgres."
  type        = string
  default     = "debezium_slot"
}

variable "source_tables" {
  description = "Tabelas capturadas pelo Debezium, com schema."
  type        = list(string)
  default     = ["public.users", "public.movies", "public.rentals"]
}

variable "delta_writer_batch_records" {
  description = "Quantidade de registros que fecha um lote no delta-writer."
  type        = number
  default     = 500
}

variable "delta_writer_batch_seconds" {
  description = "Idade maxima de um lote no delta-writer, em segundos."
  type        = number
  default     = 30
}

variable "seed_users" {
  description = "Usuarios criados na carga inicial."
  type        = number
  default     = 20
}

variable "seed_movies" {
  description = "Filmes criados na carga inicial."
  type        = number
  default     = 30
}

variable "seed_rentals" {
  description = "Alugueis criados na carga inicial."
  type        = number
  default     = 50
}

variable "generator_load" {
  description = "Replicas de cada gerador continuo. 0 mantem a carga parada."
  type = object({
    insert = number
    update = number
    delete = number
  })

  default = {
    insert = 1
    update = 1
    delete = 1
  }
}

variable "generator_intervals" {
  description = "Intervalo entre operacoes de cada gerador continuo."
  type = object({
    insert = string
    update = string
    delete = string
  })

  default = {
    insert = "500ms"
    update = "1s"
    delete = "2s"
  }
}
