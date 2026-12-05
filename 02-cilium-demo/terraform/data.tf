data "aws_partition" "current" {}

# Region of the AWS provider (AWS_REGION or profile).
data "aws_region" "current" {}

data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}
