# ---------------------------------------------------------------------------
# EKS cluster IAM role
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "cluster_assume_role" {
  statement {
    effect = "Allow"
    actions = [
      "sts:AssumeRole",
      "sts:TagSession"
    ]

    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "${local.common_name}-cluster-role"
  assume_role_policy = data.aws_iam_policy_document.cluster_assume_role.json
}

resource "aws_iam_role_policy_attachment" "cluster_eks_policy" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ---------------------------------------------------------------------------
# EKS worker node IAM role
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "node_assume_role" {
  statement {
    effect = "Allow"
    actions = [
      "sts:AssumeRole",
      "sts:TagSession"
    ]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "${local.common_name}-node-role"
  assume_role_policy = data.aws_iam_policy_document.node_assume_role.json
}

resource "aws_iam_role_policy_attachment" "node_worker_policy" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "node_ecr_read_only" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# ---------------------------------------------------------------------------
# IRSA: the OIDC provider lets IAM trust service account tokens of this cluster
# ---------------------------------------------------------------------------
resource "aws_iam_openid_connect_provider" "eks" {
  url            = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]
}

# ---------------------------------------------------------------------------
# Cilium operator IAM role (IRSA)
# In ENI IPAM mode the operator manages ENIs and pod IPs through the EC2 API.
# Only the kube-system/cilium-operator service account can assume this role,
# so the node role stays without ENI permissions.
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "cilium_operator_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.eks.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:sub"
      values   = ["system:serviceaccount:kube-system:cilium-operator"]
    }
  }
}

resource "aws_iam_role" "cilium_operator" {
  name               = "${local.common_name}-cilium-operator"
  assume_role_policy = data.aws_iam_policy_document.cilium_operator_assume_role.json
}

resource "aws_iam_role_policy_attachment" "cilium_operator" {
  role       = aws_iam_role.cilium_operator.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKS_CNI_Policy"
}

# ---------------------------------------------------------------------------
# AWS Load Balancer Controller IAM role (IRSA)
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "nlb_controller_assume_role" {
  count = local.enable_nlb_iam_permissions ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.eks.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:sub"
      values   = ["system:serviceaccount:kube-system:aws-load-balancer-controller"]
    }
  }
}

resource "aws_iam_role" "nlb_controller" {
  count = local.enable_nlb_iam_permissions ? 1 : 0

  name               = "${local.common_name}-aws-load-balancer-controller"
  assume_role_policy = data.aws_iam_policy_document.nlb_controller_assume_role[0].json
}

locals {
  nlb_controller_version     = "3.6.2"
  nlb_controller_policy_file = "${path.module}/aws-load-balancer-controller-v${local.nlb_controller_version}-iam-policy.json"
}

# Downloads the official controller IAM policy; reruns when the version changes.
# Docs: https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/deploy/installation/
resource "terraform_data" "nlb_controller_policy_download" {
  count = local.enable_nlb_iam_permissions ? 1 : 0

  triggers_replace = [local.nlb_controller_version]

  provisioner "local-exec" {
    command = "curl -fsSL -o ${local.nlb_controller_policy_file} https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v${local.nlb_controller_version}/docs/install/iam_policy.json"
  }
}

resource "aws_iam_policy" "nlb_controller" {
  count = local.enable_nlb_iam_permissions ? 1 : 0

  name   = "aws-nlb-iam-policy"
  policy = file(local.nlb_controller_policy_file)

  depends_on = [terraform_data.nlb_controller_policy_download]
}

resource "aws_iam_role_policy_attachment" "nlb_controller" {
  count = local.enable_nlb_iam_permissions ? 1 : 0

  role       = aws_iam_role.nlb_controller[0].name
  policy_arn = aws_iam_policy.nlb_controller[0].arn
}
