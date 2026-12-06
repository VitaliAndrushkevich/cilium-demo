locals {
  common_name                = "cilium-demo-02"
  cluster_version            = "1.37"
  is_eks_initialized         = true
  enable_nlb_iam_permissions = true

  region = data.aws_region.current.region
  # shortcut: first two AZs, fails in regions with fewer than two.
  az_a = data.aws_availability_zones.available.names[0]
  az_b = data.aws_availability_zones.available.names[1]

  # EKS managed add-ons, installed by aws_eks_addon.this.
  eks_addons = toset([
    "coredns",
    "metrics-server",
    "eks-node-monitoring-agent",
  ])
}
