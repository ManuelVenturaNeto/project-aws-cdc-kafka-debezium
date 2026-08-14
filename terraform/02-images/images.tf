resource "docker_image" "this" {
  for_each = local.images

  name         = "${local.repository_urls[each.key]}:${var.image_tag}"
  force_remove = true

  build {
    context    = each.value.context
    dockerfile = each.value.dockerfile
    platform   = var.build_platform
  }

  triggers = {
    source_hash = local.source_hashes[each.key]
    image_tag   = var.image_tag
    platform    = var.build_platform
  }
}

resource "docker_registry_image" "this" {
  for_each = docker_image.this

  name          = each.value.name
  keep_remotely = var.keep_images_on_destroy

  triggers = {
    image_id = each.value.image_id
  }
}
