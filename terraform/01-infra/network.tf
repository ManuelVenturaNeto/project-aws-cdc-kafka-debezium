module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.6.1"

  name = "${var.name_prefix}-vpc"
  cidr = var.vpc_cidr
  azs  = local.azs # eks exige minimo de 2 azs para lidar com o control plan

  private_subnets = [cidrsubnet(var.vpc_cidr, 8, 1), cidrsubnet(var.vpc_cidr, 8, 2)] #cidrsubnet(var.vpc_cidr, 8, 1) -> "10.0.0.0/16" -> /16 + 8 = /24 -> 10.0.1.0/24

  public_subnets  = [cidrsubnet(var.vpc_cidr, 8, 101), cidrsubnet(var.vpc_cidr, 8, 102)]

  enable_nat_gateway = true
  single_nat_gateway = true # para teste pois gera spof
  # one_nat_gateway_per_az = true # para prd

  enable_dns_hostnames = true
  enable_dns_support   = true

  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
}

resource "aws_vpc_endpoint" "s3" {
  # O delta-writer roda numa subnet privada e escreve continuamente no S3. Sem endpoint, o caminho de cada byte é:
  # pod (10.0.1.x) → route table privada → 0.0.0.0/0 → NAT Gateway → Internet Gateway → S3
  # Um Gateway Endpoint não é um servidor nem uma ENI — não tem IP, não custa nada. Ele é uma entrada de rota. Ao criar este recurso, a AWS injeta nas route tables indicadas:
  # pl-63a5400 (prefix list do S3 em us-east-1)  →  vpce-xxxxx

  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = {
    Name = "${var.name_prefix}-s3-endpoint"
  }
}
