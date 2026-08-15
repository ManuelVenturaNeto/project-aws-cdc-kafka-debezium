resource "aws_ecr_repository" "this" {
  for_each = toset(var.ecr_repositories)

  name         = "${var.name_prefix}/${each.value}"
  force_delete = true # usar em teste para gerar destroy

  image_scanning_configuration {
    scan_on_push = true # não impede de fazer o push automatico. Apenas notifica as vulnerabilidades conhecidas.
  }
}

resource "aws_ecr_lifecycle_policy" "expire_untagged" {
  for_each = aws_ecr_repository.this

  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Remove imagens sem tag apos 7 dias"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = {
          type = "expire"
        }
      }
    ]
  })
}
