variable "region" {
  description = "Regiao AWS onde o stack e criado."
  type        = string
}

variable "name_prefix" {
  description = "Prefixo aplicado ao nome de todos os recursos."
  type        = string
}

variable "kubernetes_version" {
  description = "Versao do Kubernetes do cluster EKS."
  type        = string
}

variable "cdc_namespace" {
  description = "Namespace do Kubernetes onde o pipeline CDC roda."
  type        = string
}

variable "delta_writer_service_account" {
  description = "ServiceAccount do consumidor que grava as tabelas Delta no S3."
  type        = string
}

variable "image_tag" {
  description = "Tag aplicada a todas as imagens publicadas no ECR."
  type        = string
}
