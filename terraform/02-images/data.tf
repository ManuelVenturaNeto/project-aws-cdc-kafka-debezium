data "terraform_remote_state" "infra" {
  backend = "local"

  config = {
    path = var.infra_state_path
  }
}

data "aws_ecr_authorization_token" "this" {}

locals {
  infra           = data.terraform_remote_state.infra.outputs
  repository_urls = local.infra.ecr_repository_urls

  images = {
    kafka = {
      context    = abspath("${path.module}/../../services/kafka")
      dockerfile = "Dockerfile"
    }

    kafka-connect = {
      context    = abspath("${path.module}/../../services/kafka-connect")
      dockerfile = "Dockerfile"
    }

    delta-writer = {
      context    = abspath("${path.module}/../../services/delta-writer")
      dockerfile = "Dockerfile"
    }

    data-generator = {
      context    = abspath("${path.module}/../../services/data-generator")
      dockerfile = "Dockerfile"
    }
  }

  source_hashes = {
    for name, image in local.images :
    name => sha1(join("", [
      for file in sort(tolist(fileset(image.context, "**"))) :
      filesha1("${image.context}/${file}")
    ]))
  }
}
