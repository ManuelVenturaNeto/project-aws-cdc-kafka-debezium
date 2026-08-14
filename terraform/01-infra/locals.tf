data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  tags = {
    Project   = var.name_prefix
    ManagedBy = "terraform"
    Layer     = "01-infra"
  }

  azs = slice(data.aws_availability_zones.available.names, 0, 2)

  node_subnet_ids = [module.vpc.private_subnets[0]]

  node_labels = {
    workload = "cdc"
  }
}
