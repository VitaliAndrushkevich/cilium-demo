# ---------------------------------------------------------------------------
# EKS control plane
# ---------------------------------------------------------------------------
resource "aws_eks_cluster" "this" {
  name     = local.common_name
  role_arn = aws_iam_role.cluster.arn
  version  = local.cluster_version

  # Skip vpc-cni and kube-proxy: Cilium replaces both.
  bootstrap_self_managed_addons = false

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }

  vpc_config {
    subnet_ids = [
      module.vpc.subnets_private_raw["cilium-private-eks-a"].id,
      module.vpc.subnets_private_raw["cilium-private-eks-b"].id,
    ]

    endpoint_private_access = true
    endpoint_public_access  = true
  }

  tags = {
    Name = local.common_name
  }

  depends_on = [
    aws_iam_role_policy_attachment.cluster_eks_policy,
  ]
}

# Launch template for the IMDS hop limit.
# The default of 1 blocks IMDSv2 from pods, so the AWS Load Balancer Controller
# crashes at startup and its webhook (failurePolicy: Fail) rejects all Services.
# Hop limit 2 fixes this; http_tokens stays "required" (IMDSv2 only).
resource "aws_launch_template" "node" {
  name_prefix = "${local.common_name}-node-"

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  # disk_size is not allowed on a node group with a launch template.
  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = 20
      volume_type           = "gp3"
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"

    tags = {
      Name = "${local.common_name}-ng"
    }
  }

  tags = {
    Name = "${local.common_name}-node"
  }
}

# Managed node group: two Spot workers.
resource "aws_eks_node_group" "this" {
  count = local.is_eks_initialized ? 1 : 0

  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${local.common_name}-ng"
  node_role_arn   = aws_iam_role.node.arn

  subnet_ids = [
    module.vpc.subnets_private_raw["cilium-private-eks-a"].id,
    module.vpc.subnets_private_raw["cilium-private-eks-b"].id,
  ]

  capacity_type  = "SPOT"
  instance_types = ["t3.small"]

  launch_template {
    id      = aws_launch_template.node.id
    version = aws_launch_template.node.latest_version
  }

  scaling_config {
    desired_size = 2
    min_size     = 2
    max_size     = 2
  }

  update_config {
    max_unavailable = 1
  }

  tags = {
    Name = "${local.common_name}-ng"
  }

  depends_on = [
    aws_iam_role_policy_attachment.node_worker_policy,
    aws_iam_role_policy_attachment.node_ecr_read_only,
    module.vpc,
  ]
}

resource "aws_eks_addon" "this" {
  for_each = local.is_eks_initialized ? local.eks_addons : toset([])

  cluster_name = aws_eks_cluster.this.name
  addon_name   = each.value

  depends_on = [
    aws_eks_node_group.this,
  ]
}