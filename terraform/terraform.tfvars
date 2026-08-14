region             = "us-east-1"
name_prefix        = "project-cdc"
kubernetes_version = "1.34"

cdc_namespace = "cdc"

# ServiceAccounts que recebem permissao AWS via EKS Pod Identity.
delta_writer_service_account = "delta-writer"

# Tag das imagens publicadas no ECR pela camada 02.
image_tag = "v1"
