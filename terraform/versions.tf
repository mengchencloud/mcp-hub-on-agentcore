terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # aws_bedrockagentcore_* resources require a recent provider release.
      version = ">= 6.60.0"
    }
  }
}

provider "aws" {
  region = var.region
}
