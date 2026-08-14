variable "infra_state_path" {
  description = "Caminho do state da camada 01."
  type        = string
  default     = "../01-infra/terraform.tfstate"
}

variable "build_platform" {
  description = "Plataforma alvo das imagens. Precisa casar com o ami_type dos nodes."
  type        = string
  default     = "linux/amd64"
}

variable "keep_images_on_destroy" {
  description = "Manter as imagens no ECR ao destruir esta camada."
  type        = bool
  default     = false
}
