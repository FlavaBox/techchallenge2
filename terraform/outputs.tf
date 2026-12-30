output "cluster_name" {
  description = "Name of the EKS cluster"
  value       = module.eks.cluster_name
}

output "aws_region" {
  description = "AWS region"
  value       = var.aws_region
}

output "ecr_repository_url" {
  description = "URL of the ECR repository for the app image"
  value       = aws_ecr_repository.app.repository_url
}

output "configure_kubectl" {
  description = "Command that connects kubectl to the cluster"
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}"
}

output "jenkins_public_ip" {
  description = "Public IP address of the Jenkins EC2 server"
  value       = aws_instance.jenkins.public_ip
}

output "jenkins_url" {
  description = "Web address for the Jenkins UI"
  value       = "http://${aws_instance.jenkins.public_ip}:8080"
}

output "github_actions_role_arn" {
  description = "IAM role ARN assumed by GitHub Actions on the gitops branch"
  value       = aws_iam_role.github_actions_ecr.arn
}