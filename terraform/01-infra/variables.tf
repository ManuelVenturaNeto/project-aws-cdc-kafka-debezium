variable "vpc_cidr" {
  description = "Bloco CIDR da VPC."
  type        = string
  default     = "10.0.0.0/16"
}

variable "node_instance_type" {
  description = "Tipo das instancias do node group."
  type        = string
  default     = "m5.large"
}

variable "node_count" {
  description = "Quantidade de nodes do node group."
  type        = number
  default     = 2
}

variable "node_disk_size" {
  description = "Tamanho do volume raiz de cada node, em GB."
  type        = number
  default     = 50
}

variable "db_instance_class" {
  description = "Classe da instancia RDS."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_allocated_storage" {
  description = "Armazenamento do RDS, em GB."
  type        = number
  default     = 20
}

variable "db_engine_version" {
  description = "Versao major do Postgres."
  type        = string
  default     = "17"
}

variable "db_name" {
  description = "Nome da base criada no RDS."
  type        = string
  default     = "main_movie"
}

variable "db_username" {
  description = "Usuario master do RDS."
  type        = string
  default     = "postgres"
}

variable "db_max_slot_wal_keep_size_mb" {
  description = "Teto de WAL retido por replication slot inativo, em MB."
  type        = number
  default     = 8192
}

variable "ecr_repositories" {
  description = "Repositorios ECR criados vazios e preenchidos pela camada 02."
  type        = list(string)
  default     = ["kafka", "kafka-connect", "delta-writer", "data-generator"]
}
