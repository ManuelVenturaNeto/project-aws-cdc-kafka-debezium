
output "region" {
  description = "Regiao do stack."
  value       = var.region
}

output "vpc_id" {
  description = "ID da VPC."
  value       = module.vpc.vpc_id
}

output "private_subnet_ids" {
  description = "Subnets privadas da VPC."
  value       = module.vpc.private_subnets
}

output "cluster_name" {
  description = "Nome do cluster EKS."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "Endpoint da API do cluster."
  value       = module.eks.cluster_endpoint
}

output "node_labels" {
  description = <<-EOT
    Labels aplicados aos nodes do node group. A camada 03 usa em nodeAffinity
    para restringir onde os pods podem ser agendados.
  EOT
  value       = local.node_labels
}

output "cluster_ca_data" {
  description = "CA do cluster, em base64. Usado pelo provider kubernetes na camada 03."
  value       = module.eks.cluster_certificate_authority_data
}

output "node_security_group_id" {
  description = "Security group dos nodes."
  value       = module.eks.node_security_group_id
}

output "db_host" {
  description = "Endereco do RDS Postgres."
  value       = aws_db_instance.postgres.address
}

output "db_port" {
  description = "Porta do RDS Postgres."
  value       = aws_db_instance.postgres.port
}

output "db_name" {
  description = "Nome da base. Deve bater com DB_NAME do data-generator."
  value       = aws_db_instance.postgres.db_name
}

output "db_username" {
  description = "Usuario master do RDS."
  value       = aws_db_instance.postgres.username
}

output "db_master_secret_arn" {
  description = <<-EOT
    ARN do segredo no Secrets Manager com usuario e senha do RDS. A camada 03
    le este segredo e injeta num Secret do Kubernetes.
  EOT
  value       = aws_db_instance.postgres.master_user_secret[0].secret_arn
}

output "delta_bucket" {
  description = "Bucket S3 das tabelas Delta."
  value       = aws_s3_bucket.delta.id
}

output "delta_bucket_arn" {
  description = "ARN do bucket das tabelas Delta."
  value       = aws_s3_bucket.delta.arn
}

output "ecr_repository_urls" {
  description = "Mapa nome curto -> URL do repositorio ECR. Consumido pelas camadas 02 e 03."
  value       = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "ecr_registry" {
  description = "Host do registry ECR, sem o caminho do repositorio."
  value       = split("/", values(aws_ecr_repository.this)[0].repository_url)[0]
}

output "cdc_namespace" {
  description = "Namespace onde a camada 03 deve criar o pipeline."
  value       = var.cdc_namespace
}

output "delta_writer_service_account" {
  description = <<-EOT
    ServiceAccount que a camada 03 precisa criar com este nome exato, neste
    namespace, para o pod herdar a role de escrita no S3.
  EOT
  value       = var.delta_writer_service_account
}

output "delta_writer_role_arn" {
  description = "Role IAM associada ao delta-writer via Pod Identity."
  value       = aws_iam_role.delta_writer.arn
}
