module "vpc" {
  source  = "ViktorUJ/vpc/aws"
  version = "~>1.0"

  tags_default = {
    "Author"    = "Vitali Andrushkevich <andrushkevich.vitaly@gmail.com>"
    "Terraform" = "true"
  }

  vpc = {
    name = "cilium-demo-02-vpc"
    cidr = "10.20.0.0/16"
  }

  subnets = {
    public = {
      "cilium-public-bastion" = {
        name        = "cilium-demo-02-public"
        cidr        = "10.20.1.0/24"
        az          = local.az_a
        nat_gateway = "DEFAULT"
        # Lets the AWS Load Balancer Controller place internet-facing NLBs here.
        tags = {
          "kubernetes.io/role/elb" = "1"
        }
      }
    }
    private = {
      # EKS requires subnets in at least two Availability Zones for the
      # control plane cross-account ENIs, even for a single-node demo.
      "cilium-private-eks-a" = {
        name        = "cilium-private-eks-a"
        cidr        = "10.20.11.0/24"
        az          = local.az_a
        nat_gateway = "SINGLE"
        # Lets the AWS Load Balancer Controller place internal NLBs here.
        tags = {
          "kubernetes.io/role/internal-elb" = "1"
        }
      }
      "cilium-private-eks-b" = {
        name        = "cilium-private-eks-b"
        cidr        = "10.20.12.0/24"
        az          = local.az_b
        nat_gateway = "SINGLE"
        # Lets the AWS Load Balancer Controller place internal NLBs here.
        tags = {
          "kubernetes.io/role/internal-elb" = "1"
        }
      }
    }
  }
}
