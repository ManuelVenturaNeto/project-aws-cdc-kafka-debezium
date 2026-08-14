resource "aws_s3_bucket" "delta" {
  bucket_prefix = "${var.name_prefix}-delta-"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "delta" {
  bucket = aws_s3_bucket.delta.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "delta" {
  bucket = aws_s3_bucket.delta.id

  versioning_configuration {
    status = "Suspended"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "delta" {
  bucket = aws_s3_bucket.delta.id

  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}
