data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    actions = ["sts:AssumeRole", "sts:TagSession"]
  }
}

resource "aws_iam_role" "ebs_csi" {
  name_prefix           = "${var.name_prefix}-ebs-csi-"
  assume_role_policy    = data.aws_iam_policy_document.pod_identity_trust.json
  force_detach_policies = true
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_pod_identity_association" "ebs_csi" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
  role_arn        = aws_iam_role.ebs_csi.arn
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name                = module.eks.cluster_name
  addon_name                  = "aws-ebs-csi-driver"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [
    module.eks,
    aws_eks_pod_identity_association.ebs_csi,
    aws_iam_role_policy_attachment.ebs_csi,
  ]
}

data "aws_iam_policy_document" "delta_writer" {
  statement {
    effect = "Allow"

    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
    ]

    resources = ["${aws_s3_bucket.delta.arn}/*"]
  }

  statement {
    effect = "Allow"

    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
      "s3:ListBucketMultipartUploads",
    ]

    resources = [aws_s3_bucket.delta.arn]
  }
}

resource "aws_iam_role" "delta_writer" {
  name_prefix           = "${var.name_prefix}-delta-writer-"
  assume_role_policy    = data.aws_iam_policy_document.pod_identity_trust.json
  force_detach_policies = true
}

resource "aws_iam_role_policy" "delta_writer" {
  name_prefix = "delta-s3-"
  role        = aws_iam_role.delta_writer.id
  policy      = data.aws_iam_policy_document.delta_writer.json
}

resource "aws_eks_pod_identity_association" "delta_writer" {
  cluster_name    = module.eks.cluster_name
  namespace       = var.cdc_namespace
  service_account = var.delta_writer_service_account
  role_arn        = aws_iam_role.delta_writer.arn
}
