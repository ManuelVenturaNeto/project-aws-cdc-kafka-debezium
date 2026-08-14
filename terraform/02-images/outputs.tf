output "image_references" {
  description = "Mapa nome curto -> referencia completa da imagem publicada no ECR."
  value       = { for name, image in docker_registry_image.this : name => image.name }
}

output "image_digests" {
  description = "Mapa nome curto -> digest sha256 da imagem publicada."
  value       = { for name, image in docker_registry_image.this : name => image.sha256_digest }
}

output "image_tag" {
  description = "Tag aplicada nesta publicacao."
  value       = var.image_tag
}
