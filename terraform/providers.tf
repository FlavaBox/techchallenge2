provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "techchallenge2"
      ManagedBy = "terraform"
    }
  }
}

data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}