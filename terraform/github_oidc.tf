# Read the existing GitHub Actions OIDC provider created in Tech Challenge 1.
# AWS allows only one provider per URL per account, so we reference it with a data
# source instead of creating a duplicate (and terraform destroy will leave it intact).
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

# IAM role assumed by GitHub Actions on the gitops branch via OIDC.
# Lists both standard and immutable-ID subject formats so the trust policy
# works regardless of whether GitHub includes numeric owner/repo IDs.
resource "aws_iam_role" "github_actions_ecr" {
  name = "${var.cluster_name}-github-actions-ecr"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Federated = data.aws_iam_openid_connect_provider.github.arn
        }
        Action = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:sub" = [
              "repo:${var.github_owner}/${var.github_repo}:ref:refs/heads/gitops",
              "repo:${var.github_owner}@${var.github_owner_id}/${var.github_repo}@${var.github_repo_id}:ref:refs/heads/gitops",
            ]
          }
        }
      }
    ]
  })
}

# Least-privilege policy: push images to this project's ECR repo only.
# No EKS permissions are needed because Argo CD pulls changes from Git.
resource "aws_iam_role_policy" "github_actions_ecr" {
  name = "${var.cluster_name}-github-actions-ecr-push"
  role = aws_iam_role.github_actions_ecr.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:CompleteLayerUpload",
          "ecr:InitiateLayerUpload",
          "ecr:PutImage",
          "ecr:UploadLayerPart",
        ]
        Resource = aws_ecr_repository.app.arn
      }
    ]
  })
}