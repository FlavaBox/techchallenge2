variable "aws_region" {
  description = "AWS region where all resources are created"
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "Name of the EKS cluster"
  type        = string
  default     = "tc2-eks"
}

variable "kubernetes_version" {
  description = "Kubernetes version for the EKS cluster (must be in standard support)"
  type        = string
  default     = "1.36"
}

variable "vpc_cidr" {
  description = "IP address range for the VPC"
  type        = string
  default     = "10.0.0.0/16"
}

variable "node_instance_type" {
  description = "EC2 instance type for the worker nodes"
  type        = string
  default     = "t3.small"
}

variable "node_min_size" {
  description = "Minimum number of worker nodes"
  type        = number
  default     = 1
}

variable "node_desired_size" {
  description = "Number of worker nodes to start with"
  type        = number
  default     = 1
}

variable "node_max_size" {
  description = "Maximum number of worker nodes"
  type        = number
  default     = 4
}

variable "ecr_repository_name" {
  description = "Name of the ECR repository that stores the app image"
  type        = string
  default     = "hello-world"
}

variable "my_ip_cidr" {
  description = "Your public IP in CIDR form (x.x.x.x/32) allowed to reach SSH and Jenkins"
  type        = string
}

variable "jenkins_key_name" {
  description = "Existing EC2 key pair name in AWS for SSH access to Jenkins"
  type        = string
  default     = "1PU"
}

variable "jenkins_instance_type" {
  description = "EC2 instance type for the Jenkins server"
  type        = string
  default     = "t3.medium"
}

variable "github_owner" {
  description = "GitHub username or organization that owns the repository"
  type        = string
  default     = "FlavaBox"
}

variable "github_owner_id" {
  description = "Numeric GitHub owner ID (used by immutable OIDC subject claims)"
  type        = string
  default     = "20365122"
}

variable "github_repo" {
  description = "GitHub repository name"
  type        = string
  default     = "techchallenge2"
}

variable "github_repo_id" {
  description = "Numeric GitHub repository ID (used by immutable OIDC subject claims)"
  type        = string
  default     = "1516250401"
}