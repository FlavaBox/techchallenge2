# Tech Challenge 2: Hello World on Amazon EKS with Jenkins and GitOps CI/CD

This repository deploys a containerized Node.js/Express "Hello, World!" app to Amazon EKS (Kubernetes 1.36) in AWS `us-east-1`. Terraform builds the network, the EKS cluster, the Amazon ECR image repository, and a Jenkins server. A Helm chart runs the app behind an Application Load Balancer (ALB) created by the AWS Load Balancer Controller, and the Horizontal Pod Autoscaler (HPA) and Cluster Autoscaler scale pods and nodes. The project has two continuous delivery pipelines:

- **Jenkins on the `main` branch.** Jenkins polls `main`, builds the Docker image, pushes it to ECR, and deploys it to the `default` namespace with Helm.
- **GitOps on the `gitops` branch.** GitHub Actions builds the image and pushes it to ECR using OpenID Connect (OIDC), then commits the new image tag to `helm/hello-world/values-gitops.yaml`. Argo CD watches the `gitops` branch and syncs the change into the `gitops` namespace. GitHub Actions never connects to the cluster.

The GitOps app runs in its own namespace with its own ALB, so both pipelines can run side by side without interfering with each other.

> **Note on the live environment:** The AWS resources for this project were torn down after the work was documented, so the application URLs are no longer live. Follow this README to rebuild everything from scratch.

## Contents

- [Architecture](#architecture)
- [Repository structure](#repository-structure)
- [Tech stack and versions](#tech-stack-and-versions)
- [Prerequisites and environment setup](#prerequisites-and-environment-setup)
- [Deploy the application](#deploy-the-application)
- [Jenkins CI/CD (main branch)](#jenkins-cicd-main-branch)
- [How the Jenkins pipeline works](#how-the-jenkins-pipeline-works)
- [GitOps with GitHub Actions and Argo CD (gitops branch)](#gitops-with-github-actions-and-argo-cd-gitops-branch)
- [How the GitHub Actions workflow works](#how-the-github-actions-workflow-works)
- [Terraform explained](#terraform-explained)
- [Scaling design](#scaling-design)
- [Security notes](#security-notes)
- [Troubleshooting](#troubleshooting)
- [Cost](#cost)
- [Teardown](#teardown)
- [Author](#author)

## Architecture

```mermaid
flowchart LR
    dev["Developer"]

    subgraph gh["GitHub: FlavaBox/techchallenge2"]
        main["main branch<br/>app, Helm chart, Terraform, Jenkinsfile"]
        gitops["gitops branch<br/>+ workflow, Argo CD config, values-gitops.yaml"]
    end

    subgraph aws["AWS us-east-1"]
        ecr[("Amazon ECR<br/>hello-world<br/>immutable tags")]

        subgraph vpc["VPC 10.0.0.0/16, 2 Availability Zones"]
            jenkins["Jenkins EC2 (t3.medium)<br/>public subnet<br/>SSH and UI from your IP only"]

            subgraph eks["EKS cluster tc2-eks, nodes in private subnets"]
                subgraph nsdefault["namespace: default"]
                    app1["hello-world pods<br/>HPA 1 to 12"]
                end
                subgraph nsgitops["namespace: gitops"]
                    app2["hello-world-gitops pods<br/>HPA 1 to 12"]
                end
                argo["Argo CD<br/>namespace: argocd"]
                ctrl["AWS Load Balancer Controller<br/>Cluster Autoscaler<br/>Metrics Server"]
            end
        end

        alb1["ALB for Jenkins app"]
        alb2["ALB for GitOps app"]
        asg["Managed node group<br/>1 to 4 x t3.small"]
    end

    gha["GitHub Actions<br/>workflow on gitops"]
    user["Browser"]

    dev -->|"git push"| main
    dev -->|"git push"| gitops
    main -->|"Poll SCM every 2 minutes"| jenkins
    jenkins -->|"build and push BUILD-SHA tag"| ecr
    jenkins -->|"helm upgrade --install"| app1
    gitops -->|"push to app/**"| gha
    gha -->|"assume IAM role via OIDC"| ecr
    gha -->|"commit new tag to values-gitops.yaml"| gitops
    argo -->|"pull Helm chart and values"| gitops
    argo -->|"sync"| app2
    ecr -->|"image pull"| app1
    ecr -->|"image pull"| app2
    alb1 --> app1
    alb2 --> app2
    user -->|"HTTP"| alb1
    user -->|"HTTP"| alb2
    ctrl -.->|"creates ALBs from Ingresses"| alb1
    ctrl -.->|"adds or removes nodes"| asg
```

**Request flow.** A browser sends an HTTP request to an ALB's DNS name. The ALB was created by the AWS Load Balancer Controller from the app's Ingress. It forwards the request straight to a pod IP (`target-type: ip`), and the pod's Express server answers on port 3000. The ClusterIP Service gives the pods one stable address inside the cluster, which the load test uses.

**Delivery flow.** Jenkins pushes to the cluster: it builds, pushes to ECR, and runs `helm upgrade --install`. GitOps pulls from Git: GitHub Actions only builds, pushes, and writes the new tag to Git, and Argo CD inside the cluster notices the commit and applies it. In the GitOps model, no CI system holds credentials to the cluster.

## Repository structure

Both branches share the same app, Helm chart, and Terraform code. The `gitops` branch adds the GitHub Actions workflow, the Argo CD configuration, and a GitOps values file.

```text
techchallenge2/                      (main and gitops)
├── .gitignore                       Ignores .terraform/, state, *.tfvars, plan files, keys
├── Jenkinsfile                      Jenkins declarative pipeline (used on main)
├── README.md
├── app/
│   ├── .dockerignore
│   ├── Dockerfile                   node:24-alpine, runs as the non-root "node" user
│   ├── package.json                 Express 5
│   ├── package-lock.json
│   └── server.js                    GET / returns the greeting, listens on port 3000
├── helm/hello-world/
│   ├── Chart.yaml
│   ├── values.yaml                  Defaults; image.repository is a placeholder
│   ├── .helmignore
│   └── templates/
│       ├── _helpers.tpl             Names and labels
│       ├── deployment.yaml          Pods, probes, security contexts, topology spread
│       ├── service.yaml             ClusterIP, port 80 to container port 3000
│       ├── ingress.yaml             ALB Ingress
│       ├── hpa.yaml                 HPA: 1 to 12 pods at 50% CPU or memory
│       └── NOTES.txt
└── terraform/
    ├── versions.tf                  Terraform and provider versions, S3 backend
    ├── providers.tf                 AWS provider, default tags, Availability Zones
    ├── variables.tf                 All settings and their defaults
    ├── vpc.tf                       VPC module: public and private subnets, one NAT gateway
    ├── eks.tf                       EKS module: cluster, add-ons, managed node group
    ├── iam.tf                       Pod Identity roles for the LB Controller and Autoscaler
    ├── ecr.tf                       ECR repository and lifecycle policy
    ├── jenkins.tf                   Jenkins EC2, security group, IAM role, EKS access entry
    ├── github_oidc.tf               IAM role for GitHub Actions (OIDC)
    ├── outputs.tf                   Cluster name, ECR URL, Jenkins URL, role ARN, etc.
    └── .terraform.lock.hcl          Locked provider versions

Added on the gitops branch only:
├── .github/workflows/gitops.yml     GitHub Actions CI: build, push, update the tag in Git
├── argocd/
│   ├── values-argocd.yaml           Lightweight Argo CD Helm values
│   └── hello-world-gitops.yaml      Argo CD Application (bootstrap manifest)
└── helm/hello-world/
    └── values-gitops.yaml           GitOps image repository and tag (updated by CI)
```

## Tech stack and versions

| Component | Version | Where it is set |
|---|---|---|
| Node.js base image | `node:24-alpine` | `app/Dockerfile` |
| Express | `^5.3.0` | `app/package.json` |
| Terraform | `>= 1.11.0` | `terraform/versions.tf` |
| AWS provider | `~> 6.59` (locked to 6.75.0) | `versions.tf`, `.terraform.lock.hcl` |
| VPC module | `terraform-aws-modules/vpc/aws` 6.9.0 | `terraform/vpc.tf` |
| EKS module | `terraform-aws-modules/eks/aws` 21.31.0 | `terraform/eks.tf` |
| EKS Pod Identity module | `terraform-aws-modules/eks-pod-identity/aws` 2.12.0 | `terraform/iam.tf` |
| Kubernetes (EKS) | 1.36 | `terraform/variables.tf` |
| Worker nodes | `t3.small`, Amazon Linux 2023, 1 to 4 nodes | `variables.tf`, `eks.tf` |
| Jenkins server | `t3.medium`, Amazon Linux 2023, Java 21 | `terraform/jenkins.tf` |
| kubectl on Jenkins | v1.36.8 (checksum verified) | `terraform/jenkins.tf` |
| Helm chart (app) | `hello-world` 0.1.0 | `helm/hello-world/Chart.yaml` |
| Metrics Server chart | 3.14.0 | install command |
| AWS Load Balancer Controller chart | 3.8.0 | install command |
| Cluster Autoscaler chart | 9.61.0, image `v1.36.2` | install command |
| Argo CD chart | 10.20.14 (Argo CD v3.6.7) | install command |
| GitHub Actions | `actions/checkout@v7`, `aws-actions/configure-aws-credentials@v6`, `aws-actions/amazon-ecr-login@v2` | `.github/workflows/gitops.yml` |

## Prerequisites and environment setup

### AWS and GitHub

- An AWS account with permissions to create VPCs, EKS clusters, EC2 instances, IAM roles, ECR repositories, and S3 buckets. Don't use the root user for daily work.
- An EC2 key pair in `us-east-1`. The Terraform default is `1PU`. If yours has a different name, add `jenkins_key_name = "<YOUR_KEY_PAIR>"` to `terraform/terraform.tfvars`.
- A GitHub account and a **private** repository for the code. This project uses `FlavaBox/techchallenge2`.
- The GitHub Actions OIDC provider (`token.actions.githubusercontent.com`) in IAM. It is needed only for the GitOps path. See [GitOps](#gitops-with-github-actions-and-argo-cd-gitops-branch).
- Two fine-grained GitHub personal access tokens, created later in the steps: one for Jenkins and one for Argo CD. Both are read-only and limited to this repository.

### Tools

Commands in this README are written for **Windows PowerShell** in VS Code. Differences for macOS, Linux, Git Bash, and PowerShell 7 are noted where they matter.

On Windows, install the missing tools with winget:

```powershell
winget install Kubernetes.kubectl
winget install Helm.Helm
winget install Git.Git
winget install Hashicorp.Terraform
winget install Amazon.AWSCLI
winget install Docker.DockerDesktop
winget install OpenJS.NodeJS.LTS
```

On macOS, use Homebrew instead, for example `brew install kubectl helm git terraform awscli node` and `brew install --cask docker`. On Linux, use your distribution's packages or the official install instructions for each tool.

1. Close and reopen the terminal so it picks up the updated PATH.
2. Start Docker Desktop and wait until it says the engine is running.
3. Check each tool:

   ```powershell
   git --version
   node --version
   docker version
   terraform version
   aws --version
   kubectl version --client
   helm version
   ```

   Terraform must be 1.11 or newer, because S3 native state locking needs it. Helm 3 or 4 both work.
4. Set the AWS CLI region:

   ```powershell
   aws configure set region us-east-1
   ```

5. Confirm the AWS CLI is signed in:

   ```powershell
   aws sts get-caller-identity
   ```

### Get the code

1. Clone the repository. For a private repository, Git asks you to sign in to GitHub.

   ```powershell
   git clone https://github.com/FlavaBox/techchallenge2.git
   cd techchallenge2
   ```

2. Confirm you are on `main`:

   ```powershell
   git branch --show-current
   ```

3. If you are using your own repository or fork, update `github_owner`, `github_repo`, `github_owner_id`, and `github_repo_id` in `terraform/variables.tf`, and `repoURL` in `argocd/hello-world-gitops.yaml` on the `gitops` branch. The numeric IDs are only needed for the GitOps trust policy.

### Optional: run the app locally

1. Install dependencies and start the app:

   ```powershell
   cd app
   npm ci
   npm start
   ```

2. Open `http://localhost:3000`. Stop the app with `Ctrl+C`.
3. Build and run the Docker image:

   ```powershell
   docker build -t hello-world .
   docker run -d -p 8080:3000 --name hello-world hello-world
   ```

4. Open `http://localhost:8080`, then clean up:

   ```powershell
   docker stop hello-world
   docker rm hello-world
   cd ..
   ```

## Deploy the application

Run every command from the repository root unless a step says otherwise. Creating the cluster starts hourly AWS charges (see [Cost](#cost)).

### 1. Create the remote state bucket

Terraform stores its state in S3 so there is one shared, versioned copy, and it uses S3 native locking so two runs can't change the state at the same time.

1. Choose a bucket name that is unique across all of AWS, all lowercase, for example `<STATE_BUCKET_NAME>`. The name in `terraform/versions.tf` is the bucket used for the original deployment, and it was deleted during teardown.
2. Create the bucket:

   ```powershell
   aws s3api create-bucket --bucket <STATE_BUCKET_NAME> --region us-east-1
   ```

3. Turn on versioning, so a damaged state file can be restored:

   ```powershell
   aws s3api put-bucket-versioning --bucket <STATE_BUCKET_NAME> --versioning-configuration Status=Enabled
   ```

4. Block all public access:

   ```powershell
   aws s3api put-public-access-block --bucket <STATE_BUCKET_NAME> --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
   ```

   New buckets are encrypted by default, and the backend also sets `encrypt = true`.
5. Open `terraform/versions.tf` and set `bucket` in the `backend "s3"` block to `<STATE_BUCKET_NAME>`. This is a local edit. If you commit it, anyone reproducing the project has to change it again.

### 2. Set your IP address for Jenkins

1. Find your public IP address:

   ```powershell
   (Invoke-RestMethod https://checkip.amazonaws.com).Trim()
   ```

2. Create `terraform/terraform.tfvars` with that IP followed by `/32`:

   ```hcl
   my_ip_cidr = "<YOUR_IP>/32"
   ```

   `my_ip_cidr` has no default, so Terraform asks for it if this file is missing. `.gitignore` excludes `*.tfvars`, so your IP stays out of Git. The Jenkins security group allows SSH (port 22) and the Jenkins UI (port 8080) only from this address.

### 3. Create the infrastructure

The current Terraform code includes `github_oidc.tf`, which reads the GitHub Actions OIDC provider `token.actions.githubusercontent.com`. If that provider does not exist in your account, create it before the first apply (see [GitOps step 1](#1-create-the-github-actions-iam-role-on-main)). Otherwise the plan fails on that data source.

The current Terraform code creates everything in one apply: the VPC, the EKS cluster and node group, the Pod Identity roles, the ECR repository, the Jenkins server with its IAM role and EKS access, and the GitHub Actions OIDC role.

1. Initialize Terraform and connect to the S3 backend:

   ```powershell
   terraform -chdir=terraform init
   ```

2. Check the formatting and validate the code:

   ```powershell
   terraform -chdir=terraform fmt
   terraform -chdir=terraform validate
   ```

3. Create and save a plan:

   ```powershell
   terraform -chdir=terraform plan -out=tfplan
   ```

4. Read the summary line. On a fresh setup it should end with `0 to change, 0 to destroy`. If it shows anything to destroy, stop and investigate.
5. Apply the saved plan. This takes about 15 to 20 minutes, mostly for the EKS control plane.

   ```powershell
   terraform -chdir=terraform apply tfplan
   ```

6. Show the outputs:

   ```powershell
   terraform -chdir=terraform output
   ```

   | Output | Meaning |
   |---|---|
   | `cluster_name` | `tc2-eks` |
   | `aws_region` | `us-east-1` |
   | `ecr_repository_url` | ECR repository address, `<ACCOUNT_ID>.dkr.ecr.us-east-1.amazonaws.com/hello-world` |
   | `configure_kubectl` | Command that connects kubectl to the cluster |
   | `jenkins_public_ip` | Public IP of the Jenkins server |
   | `jenkins_url` | Jenkins UI address, `http://<JENKINS_IP>:8080` |
   | `github_actions_role_arn` | IAM role that GitHub Actions assumes for GitOps |

### 4. Connect kubectl and check the nodes

1. Connect kubectl to the cluster:

   ```powershell
   aws eks update-kubeconfig --region us-east-1 --name tc2-eks
   ```

2. List the nodes. You should see 1 node that is `Ready`, with a version starting with `v1.36`:

   ```powershell
   kubectl get nodes
   ```

3. Check the pod limit per node. The `PODS` column should show **110**:

   ```powershell
   kubectl get nodes -o custom-columns=NAME:.metadata.name,PODS:.status.allocatable.pods
   ```

### 5. Install the cluster add-ons

1. Add the Helm chart repositories:

   ```powershell
   helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
   helm repo add eks https://aws.github.io/eks-charts
   helm repo add autoscaler https://kubernetes.github.io/autoscaler
   helm repo update
   ```

2. Install Metrics Server, which supplies the CPU and memory numbers the HPA uses:

   ```powershell
   helm upgrade --install metrics-server metrics-server/metrics-server --namespace kube-system --version 3.14.0
   ```

3. After about a minute, check that metrics are available:

   ```powershell
   kubectl top nodes
   ```

4. Look up the cluster's VPC ID. There is no `vpc_id` output, so this asks EKS:

   ```powershell
   $VPC_ID = aws eks describe-cluster --name tc2-eks --query cluster.resourcesVpcConfig.vpcId --output text
   ```

5. Install the AWS Load Balancer Controller. It creates an ALB for each Ingress. The service account name must be `aws-load-balancer-controller`, because that is the name the Terraform Pod Identity association is linked to.

   ```powershell
   helm install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system --version 3.8.0 --set clusterName=tc2-eks --set region=us-east-1 --set vpcId=$VPC_ID --set serviceAccount.create=true --set serviceAccount.name=aws-load-balancer-controller
   ```

6. Wait until the controller shows `2/2` ready:

   ```powershell
   kubectl get deployment -n kube-system aws-load-balancer-controller
   ```

7. Install Cluster Autoscaler. The image tag is pinned to `v1.36.2` so the autoscaler matches the cluster's Kubernetes minor version. The chart's default image is newer.

   ```powershell
   helm upgrade --install cluster-autoscaler autoscaler/cluster-autoscaler -n kube-system --version 9.61.0 --set autoDiscovery.clusterName=tc2-eks --set awsRegion=us-east-1 --set rbac.serviceAccount.name=cluster-autoscaler --set image.tag=v1.36.2
   ```

8. Wait until the autoscaler shows `1/1` ready. The chart names the Deployment `cluster-autoscaler-aws-cluster-autoscaler`:

   ```powershell
   kubectl get deployment -n kube-system cluster-autoscaler-aws-cluster-autoscaler
   ```

### 6. Build and push the first image to ECR

1. Check the Helm chart before deploying it:

   ```powershell
   helm lint ./helm/hello-world
   helm template hello-world ./helm/hello-world
   ```

2. Save the ECR repository URL and the registry address (the part before the first `/`):

   ```powershell
   $ECR = terraform -chdir=terraform output -raw ecr_repository_url
   $REGISTRY = $ECR.Split("/")[0]
   ```

3. Log in to ECR:

   ```powershell
   docker login --username AWS --password (aws ecr get-login-password --region us-east-1) $REGISTRY
   ```

   In Windows PowerShell 5.1, don't pipe the password with `--password-stdin`. The pipe changes the encoding and ECR answers `400 Bad Request`. In PowerShell 7, Git Bash, macOS, or Linux, this form works:

   ```bash
   aws ecr get-login-password --region us-east-1 | docker login --username AWS --password-stdin "$REGISTRY"
   ```

4. Build the image:

   ```powershell
   docker build -t hello-world:v1 ./app
   ```

5. Tag it with the ECR address:

   ```powershell
   docker tag hello-world:v1 "${ECR}:v1"
   ```

6. Push it:

   ```powershell
   docker push "${ECR}:v1"
   ```

   The repository uses immutable tags, so pushing `v1` again later fails because the tag already exists. That is expected.

### 7. Deploy the app with Helm

1. Install the chart. `--set` passes the real ECR URL, so the account ID is never written into `values.yaml`:

   ```powershell
   helm upgrade --install hello-world ./helm/hello-world --set image.repository=$ECR
   ```

2. Check the pod. It should be `1/1` and `Running`:

   ```powershell
   kubectl get pods -o wide
   ```

3. Check the Service, HPA, and Ingress:

   ```powershell
   kubectl get svc
   kubectl get hpa
   kubectl get ingress
   ```

   The Ingress `ADDRESS` fills in with the ALB DNS name after 2 to 3 minutes. The HPA `TARGETS` can show `<unknown>` for a minute or two until Metrics Server has data.
4. Open `http://<ALB_DNS_NAME>` in a browser. Use `http`, because the Ingress listens on port 80 only. You should see the greeting from `app/server.js`.

### 8. Load test the HPA

1. In a second terminal, watch the HPA:

   ```powershell
   kubectl get hpa -w
   ```

2. In a third terminal, watch the pods and the nodes they run on:

   ```powershell
   kubectl get pods -o wide -w
   ```

3. In the first terminal, start a load generator pod that requests the app in a loop:

   ```powershell
   kubectl run load-generator --image=busybox:1.37 --restart=Never -- /bin/sh -c "while true; do wget -q -O- http://hello-world; done"
   ```

4. Wait a few minutes. When CPU or memory passes 50% of the request, the HPA adds pods. If new pods stay `Pending` because the node is full, Cluster Autoscaler adds a node. If usage stays under 50%, start a second load pod with `load-generator-2` as the name.
5. Stop the load:

   ```powershell
   kubectl delete pod load-generator
   ```

6. Wait about 5 minutes. The HPA scales back down to 1 replica after its scale-down stabilization window. Stop the watch commands with `Ctrl+C`.

## Jenkins CI/CD (main branch)

### What Terraform creates for Jenkins

`terraform/jenkins.tf` creates:

- An Amazon Linux 2023 EC2 instance (`t3.medium`) in a public subnet, with a 30 GB encrypted gp3 disk and IMDSv2 required.
- A `user_data` script that installs Git, Docker, Java 21 (Amazon Corretto), Jenkins LTS, kubectl v1.36.8 (checksum verified), and Helm 4, adds the `jenkins` user to the `docker` group, and starts Jenkins.
- A security group that allows SSH (22) and the Jenkins UI (8080) only from `my_ip_cidr`.
- An IAM role and instance profile. The role can log in to ECR, push and pull images in the `hello-world` repository, and call `eks:DescribeCluster` on this cluster. Jenkins gets temporary credentials from the instance role, so no AWS access keys are stored on the server.
- An EKS access entry for the Jenkins role, with `AmazonEKSEditPolicy` scoped to the `default` namespace only.
- A security group rule, `eks_api_from_jenkins`, that allows the Jenkins security group to reach the EKS API on port 443. Inside the VPC, the cluster endpoint resolves to private addresses protected by the cluster security group, so without this rule Jenkins can't reach the cluster.

### First-time Jenkins setup

1. Wait about 2 minutes after the Terraform apply, then save the Jenkins IP:

   ```powershell
   $JENKINS_IP = (terraform -chdir=terraform output -raw jenkins_public_ip)
   ```

2. Connect over SSH with your key pair:

   ```powershell
   ssh -i "$HOME\.ssh\1PU.pem" ec2-user@$JENKINS_IP
   ```

3. Wait for the install script to finish. `sudo` is required:

   ```bash
   sudo cloud-init status --wait
   ```

   It should print `status: done`. If it prints `status: error`, check `sudo tail -n 50 /var/log/cloud-init-output.log`.
4. Check the tools and the Jenkins service:

   ```bash
   java -version && docker --version && kubectl version --client && helm version && sudo systemctl is-active jenkins
   ```

5. Print the one-time unlock password and copy it:

   ```bash
   sudo cat /var/lib/jenkins/secrets/initialAdminPassword
   ```

6. Type `exit` to return to PowerShell.
7. Open the Jenkins URL in a browser:

   ```powershell
   terraform -chdir=terraform output jenkins_url
   ```

8. Paste the unlock password and click **Continue**.
9. Click **Install suggested plugins** and wait for them to finish.
10. Create the first admin user, accept the default Jenkins URL, and click **Start using Jenkins**.

### Store the GitHub token in Jenkins

1. On GitHub, go to **Settings**, then **Developer settings**, then **Personal access tokens**, then **Fine-grained tokens**, and click **Generate new token**.
2. Name it `tc2-jenkins-read` and set an expiration.
3. Set **Repository access** to **Only select repositories** and pick `techchallenge2`.
4. Under **Repository permissions**, set **Contents** to **Read-only**. **Metadata** becomes read-only automatically.
5. Click **Generate token** and copy it. GitHub shows it only once.
6. In Jenkins, go to **Manage Jenkins**, then **Credentials**, then **(global)**, and click **Add Credentials**.
7. Fill in the form and click **Create**:
   - **Kind:** Username with password
   - **Username:** your GitHub username
   - **Password:** the token
   - **ID:** `github-pat`

### Create the pipeline job

1. Make sure the `Jenkinsfile` is committed and pushed to `main`.
2. On the Jenkins dashboard, click **New Item**.
3. Enter `hello-world-pipeline`, select **Pipeline**, and click **OK**.
4. Under **Triggers**, check **Poll SCM** and enter:

   ```text
   H/2 * * * *
   ```

   Jenkins checks `main` for new commits about every 2 minutes. Polling is used instead of a GitHub webhook because the Jenkins UI is only reachable from your IP, so GitHub can't call it.
5. In the **Pipeline** section, set:
   - **Definition:** Pipeline script from SCM
   - **SCM:** Git
   - **Repository URL:** `https://github.com/FlavaBox/techchallenge2.git` (or your own repository)
   - **Credentials:** the `github-pat` credential
   - **Branch Specifier:** `*/main`
   - **Script Path:** `Jenkinsfile`
6. Click **Save**.
7. Click **Build Now** to run the first build. It takes about 1 to 2 minutes, and every stage should turn green.

### How a push deploys

1. On `main`, change the greeting in `app/server.js` to something new, for example `Hello, World! Jenkins build 2`. The committed greeting on `main` is already `Hello, World! Deployed by Jenkins`.
2. Commit and push:

   ```powershell
   git add app/server.js
   git commit -m "Update greeting to prove Jenkins CI/CD"
   git push origin main
   ```

3. Within about 2 minutes, Poll SCM starts a new build. Jenkins builds the image, pushes a new tag such as `<BUILD_NUMBER>-<SHORT_SHA>`, and runs `helm upgrade --install`, which rolls out the new pods.
4. List the image tags in ECR:

   ```powershell
   aws ecr describe-images --repository-name hello-world --region us-east-1 --query "sort_by(imageDetails,& imagePushedAt)[*].[imageTags[0],imagePushedAt]" --output table
   ```

5. Refresh the ALB address from `kubectl get ingress hello-world`. The browser shows the new greeting.

## How the Jenkins pipeline works

The `Jenkinsfile` is a declarative pipeline. Jenkins checks it out from `main` along with the rest of the repository, so the pipeline is versioned with the code it builds.

### Agent and options

```groovy
agent any

options {
  disableConcurrentBuilds()
  timeout(time: 15, unit: 'MINUTES')
  buildDiscarder(logRotator(numToKeepStr: '10'))
}
```

- `agent any` runs the build on the Jenkins server itself, which has Docker, the AWS CLI, kubectl, and Helm installed.
- `disableConcurrentBuilds()` stops two builds from deploying at the same time.
- `timeout` stops a stuck build after 15 minutes.
- `buildDiscarder` keeps only the last 10 builds.

### Environment

```groovy
environment {
  PATH         = "/usr/local/bin:${env.PATH}"
  AWS_REGION   = 'us-east-1'
  CLUSTER_NAME = 'tc2-eks'
  ECR_REPO     = 'hello-world'
}
```

`PATH` adds `/usr/local/bin`, where kubectl and Helm are installed. No secrets are defined here. AWS access comes from the EC2 instance role.

### Stage: Prepare

```groovy
env.AWS_ACCOUNT_ID = sh(script: 'aws sts get-caller-identity --query Account --output text', returnStdout: true).trim()
env.ECR_REGISTRY = "${env.AWS_ACCOUNT_ID}.dkr.ecr.${env.AWS_REGION}.amazonaws.com"
env.IMAGE_REPO   = "${env.ECR_REGISTRY}/${env.ECR_REPO}"
env.GIT_SHORT    = sh(script: 'git rev-parse --short=7 HEAD', returnStdout: true).trim()
env.IMAGE_TAG    = "${env.BUILD_NUMBER}-${env.GIT_SHORT}"
```

Jenkins looks up the AWS account ID at run time, so the account ID isn't stored in the repository. It builds the ECR address and creates an image tag from the build number and the 7-character Git commit, for example `2-a1b2c3d`. Every build gets a unique tag, which satisfies the immutable tag setting, and every image can be traced back to a build and a commit.

### Stage: Build Image

```groovy
sh 'docker build -t "${IMAGE_REPO}:${IMAGE_TAG}" ./app'
```

Builds the image from `app/Dockerfile` and names it with the ECR address and the new tag.

### Stage: Push to ECR

```groovy
aws ecr get-login-password --region "${AWS_REGION}" \
  | docker login --username AWS --password-stdin "${ECR_REGISTRY}"
docker push "${IMAGE_REPO}:${IMAGE_TAG}"
```

Gets a temporary ECR password and logs Docker in without printing the password. Jenkins runs on Linux, so the pipe works here. Then it pushes the image.

### Stage: Deploy to EKS

```groovy
aws eks update-kubeconfig --region "${AWS_REGION}" --name "${CLUSTER_NAME}"
helm upgrade --install hello-world ./helm/hello-world \
  --namespace default \
  --set image.repository="${IMAGE_REPO}" \
  --set image.tag="${IMAGE_TAG}" \
  --wait \
  --timeout 5m
```

Connects to the cluster using the instance role, which the EKS access entry authorizes. Then it upgrades the `hello-world` release, or installs it if it doesn't exist, passing the ECR address and the new tag. `--wait` makes the stage wait until the new pods are ready, and fail if they aren't ready within 5 minutes.

### Stage: Verify

```groovy
kubectl rollout status deployment/hello-world -n default --timeout=120s
kubectl get pods,svc,ingress,hpa -n default
```

Confirms the rollout finished and prints the app's resources to the build log.

### Post actions

```groovy
post {
  always {
    sh '''
      if [ -n "${IMAGE_REPO:-}" ] && [ -n "${IMAGE_TAG:-}" ]; then
        docker rmi "${IMAGE_REPO}:${IMAGE_TAG}" || true
      fi
      docker image prune -f || true
    '''
  }
  ...
}
```

After every build, Jenkins removes the image it built and prunes unused layers so the 30 GB disk doesn't fill up. `success` and `failure` blocks print a summary message.

## GitOps with GitHub Actions and Argo CD (gitops branch)

In GitOps, Git is the source of truth for what runs in the cluster. GitHub Actions builds the image and records the new tag in Git. Argo CD, running inside the cluster, compares Git with the cluster and applies any difference.

### 1. Create the GitHub Actions IAM role (on main)

The role is defined in `terraform/github_oidc.tf`, which is on both branches. Apply it from `main` so both branches share one Terraform state.

1. Check whether the GitHub OIDC provider already exists in your account:

   ```powershell
   aws iam list-open-id-connect-providers
   ```

   If `token.actions.githubusercontent.com` is listed, continue. `github_oidc.tf` reads it with a data source, because AWS allows only one provider per URL in an account. If it isn't listed, create it once:

   ```powershell
   aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com --client-id-list sts.amazonaws.com
   ```

2. Plan and review. Expect **2 to add, 0 to change, 0 to destroy** if the role doesn't exist yet. If you created everything with the current code in one apply, expect no changes.

   ```powershell
   terraform -chdir=terraform plan -out=tfplan
   ```

3. Apply:

   ```powershell
   terraform -chdir=terraform apply tfplan
   ```

4. Copy the role ARN and the ECR URL for later steps:

   ```powershell
   terraform -chdir=terraform output -raw github_actions_role_arn
   terraform -chdir=terraform output -raw ecr_repository_url
   ```

The role's trust policy allows only workflows running on the `gitops` branch of this repository to assume it. Its permissions allow pushing images to the `hello-world` ECR repository and nothing else. It has no EKS permissions, because Argo CD does the deploying.

### 2. Create the gitops branch and set the repository variable

1. Create the branch from `main`:

   ```powershell
   git checkout main
   git pull origin main
   git checkout -b gitops
   git push -u origin gitops
   ```

2. On GitHub, open the repository and go to **Settings**, then **Secrets and variables**, then **Actions**.
3. Open the **Variables** tab and click **New repository variable**.
4. Set **Name** to `AWS_ROLE_ARN`, paste the `github_actions_role_arn` value, and click **Add variable**. The workflow reads it as `${{ vars.AWS_ROLE_ARN }}`, so the account ID isn't written in the workflow file.

### 3. Install Argo CD

Stay on the `gitops` branch and run commands from the repository root.

1. Add the Argo Helm repository:

   ```powershell
   helm repo add argo https://argoproj.github.io/argo-helm
   helm repo update
   ```

2. Install Argo CD with the lightweight values file:

   ```powershell
   helm upgrade --install argocd argo/argo-cd --version 10.20.14 --namespace argocd --create-namespace -f argocd/values-argocd.yaml
   ```

   `argocd/values-argocd.yaml` turns off Dex (SSO), notifications, and the ApplicationSet controller to save memory on `t3.small` nodes, and keeps the Argo CD server as a `ClusterIP` Service so it isn't exposed to the internet.
3. Wait until all four Argo CD pods are `Running` and `1/1`, then press `Ctrl+C`:

   ```powershell
   kubectl get pods -n argocd -w
   ```

   If a pod stays `Pending`, Cluster Autoscaler may be adding a second node. Give it a few minutes.

### 4. Open the Argo CD UI

1. In a second terminal, start a port-forward and leave it running while you use the UI:

   ```powershell
   kubectl port-forward svc/argocd-server -n argocd 8080:443
   ```

2. In the first terminal, decode the initial admin password:

   ```powershell
   $b64 = kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}'
   [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($b64))
   ```

3. Open `https://localhost:8080`. Accept the self-signed certificate warning (**Advanced**, then **Proceed to localhost**).
4. Sign in with username `admin` and the decoded password.

### 5. Give Argo CD read-only access to the repository

1. On GitHub, create a second fine-grained token named `tc2-argocd-readonly`, limited to `techchallenge2`, with **Contents: Read-only**.
2. Create the Argo CD repository Secret. The token is typed into a hidden prompt, so it stays out of Git and out of PowerShell history. In Windows PowerShell, paste into the hidden prompt with a right-click.

   ```powershell
   $ARGO_PAT = Read-Host "Paste your Argo CD GitHub token" -AsSecureString
   $ARGO_PAT_PLAIN = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($ARGO_PAT))
   kubectl create secret generic repo-techchallenge2 -n argocd --from-literal=type=git --from-literal=url=https://github.com/FlavaBox/techchallenge2.git --from-literal=username=FlavaBox --from-literal=password=$ARGO_PAT_PLAIN
   kubectl label secret repo-techchallenge2 -n argocd argocd.argoproj.io/secret-type=repository
   Remove-Variable ARGO_PAT, ARGO_PAT_PLAIN
   ```

3. In the Argo CD UI, go to **Settings**, then **Repositories**, and check that the repository shows **Successful**.

### 6. Add the GitOps values and bootstrap the Application

1. Create `helm/hello-world/values-gitops.yaml` with your real ECR URL. If the placeholder is left in, the pod fails with `InvalidImageName`.

   ```yaml
   # GitOps overrides for the hello-world chart.
   # GitHub Actions updates image.tag automatically on every push to app/** on the gitops branch.
   image:
     repository: <ECR_REPOSITORY_URL>
     tag: "v1"
   ```

   `v1` must already exist in ECR from the manual push.
2. Create `argocd/hello-world-gitops.yaml`. It tells Argo CD to render `helm/hello-world` from the `gitops` branch with `values-gitops.yaml`, deploy it to the `gitops` namespace, and keep it in sync automatically:

   ```yaml
   spec:
     source:
       targetRevision: gitops
       path: helm/hello-world
       helm:
         releaseName: hello-world-gitops
         valueFiles:
           - values-gitops.yaml
     destination:
       namespace: gitops
     syncPolicy:
       automated:
         prune: true
         selfHeal: true
   ```

3. Commit and push both files:

   ```powershell
   git add helm/hello-world/values-gitops.yaml argocd/
   git commit -m "Add Argo CD config and GitOps values"
   git push origin gitops
   ```

4. Register the Application with Argo CD once:

   ```powershell
   kubectl apply -f argocd/hello-world-gitops.yaml
   ```

5. In the Argo CD UI, wait until `hello-world-gitops` shows **Synced** and **Healthy**. A brief **Degraded** status right after the first sync is usually the HPA waiting for its first metrics.
6. Check the GitOps app and its own ALB:

   ```powershell
   kubectl get pods,ingress -n gitops
   ```

### 7. Add the GitHub Actions workflow

1. Create `.github/workflows/gitops.yml` (see [How the GitHub Actions workflow works](#how-the-github-actions-workflow-works)).
2. Commit and push it. This push changes the workflow file, which is one of the watched paths, so it starts the first run:

   ```powershell
   git add .github/workflows/gitops.yml
   git commit -m "Add GitHub Actions GitOps CI workflow"
   git push origin gitops
   ```

3. On GitHub, open the **Actions** tab and wait for **GitOps CI (Build, Push, Update Values)** to finish green.

### 8. How a push flows to the cluster

1. Pull first, because the workflow's bot may have committed a tag update:

   ```powershell
   git pull origin gitops
   ```

2. Change the greeting in `app/server.js` to something new, for example `Hello, World! GitOps build 2`. The committed greeting on `gitops` is already `Hello, World! Deployed by GitOps`.
3. Commit and push:

   ```powershell
   git add app/server.js
   git commit -m "Update greeting to prove GitOps CI/CD"
   git push origin gitops
   ```

4. GitHub Actions assumes the IAM role through OIDC, builds the image, and pushes it to ECR with the tag `gitops-<SHORT_SHA>`.
5. GitHub Actions updates `tag:` in `helm/hello-world/values-gitops.yaml` and pushes a commit as `github-actions[bot]`. That commit changes only the values file, so it doesn't start another run.
6. Argo CD checks Git about every 3 minutes, or right away if you click **Refresh**. It sees the new tag and rolls out new pods in the `gitops` namespace.
7. Open the GitOps ALB address from `kubectl get ingress -n gitops`. It shows the GitOps greeting. The Jenkins ALB from `kubectl get ingress -n default` still shows the Jenkins greeting.

## How the GitHub Actions workflow works

```yaml
on:
  push:
    branches:
      - gitops
    paths:
      - "app/**"
      - ".github/workflows/gitops.yml"
```

The workflow runs only on pushes to `gitops` that change the app or the workflow itself. The bot's commit to `values-gitops.yaml` doesn't match these paths, so it can't start an endless loop of builds.

```yaml
concurrency:
  group: gitops-build-${{ github.ref }}
  cancel-in-progress: false

permissions:
  id-token: write
  contents: write
```

- `concurrency` makes back-to-back pushes run one after another instead of racing to push commits.
- `id-token: write` lets the job request a GitHub OIDC token to exchange for AWS credentials.
- `contents: write` lets the job commit the new tag back to the repository.

| Step | What it does |
|---|---|
| Check out repository | `actions/checkout@v7` downloads the `gitops` branch. |
| Assume AWS IAM role via OIDC | `aws-actions/configure-aws-credentials@v6` exchanges the GitHub OIDC token for temporary credentials for the role in `vars.AWS_ROLE_ARN`. No AWS keys are stored in GitHub. |
| Log in to Amazon ECR | `aws-actions/amazon-ecr-login@v2` logs Docker in to ECR and outputs the registry address. |
| Build and push immutable image to ECR | Builds `./app`, tags it `gitops-${GITHUB_SHA::7}`, pushes it, and saves the tag as a step output. |
| Update image tag in values-gitops.yaml and commit | Uses `sed` to replace the `tag:` line in `values-gitops.yaml`, then commits as `github-actions[bot]` and pushes to `gitops`. If the tag didn't change, it skips the commit. |

## Terraform explained

| File | What it defines | Why |
|---|---|---|
| `versions.tf` | Terraform `>= 1.11.0`, AWS provider `~> 6.59`, and the S3 backend with `encrypt = true` and `use_lockfile = true`. | Version pins keep builds repeatable. Remote state in S3 is shared and versioned. `use_lockfile` uses S3 native locking instead of a DynamoDB table, which is the older method. |
| `providers.tf` | The AWS provider for `us-east-1` with default tags `Project = techchallenge2` and `ManagedBy = terraform`, plus a lookup of available Availability Zones. | Default tags make every resource easy to find and identify for cost tracking. |
| `variables.tf` | Region, cluster name, Kubernetes version, VPC CIDR, node type and sizes, ECR name, `my_ip_cidr`, Jenkins key pair and size, and GitHub owner and repository IDs. | Settings live in one place. Only `my_ip_cidr` must be supplied, in the gitignored `terraform.tfvars`. |
| `vpc.tf` | VPC module 6.9.0: `10.0.0.0/16`, 2 public and 2 private subnets across 2 Availability Zones, one NAT gateway, and the subnet tags Kubernetes uses to place load balancers. | Two zones give redundancy. Nodes stay private, and the NAT gateway lets them reach out (for example, to pull images) without being reachable from the internet. One NAT gateway keeps cost down for a learning project. |
| `eks.tf` | EKS module 21.31.0: cluster `tc2-eks` on Kubernetes 1.36, nodes in private subnets, add-ons (CoreDNS, kube-proxy, VPC CNI with prefix delegation, Pod Identity Agent), and a managed node group of 1 to 4 `t3.small` nodes. | `enable_cluster_creator_admin_permissions` gives the identity that runs Terraform admin access. Prefix delegation gives each node more pod IPs, and `maxPods: 110` raises the kubelet limit, because a `t3.small` otherwise allows only 11 pods. Node group tags let Cluster Autoscaler discover the group. |
| `iam.tf` | Pod Identity associations that give the AWS Load Balancer Controller and Cluster Autoscaler service accounts in `kube-system` their IAM roles. | Pods get short-lived AWS credentials without static keys and without annotating service accounts with role ARNs. |
| `ecr.tf` | ECR repository `hello-world` with `IMMUTABLE` tags, scan on push, AES256 encryption, `force_delete = true`, and a lifecycle policy that keeps the last 10 images. | Immutable tags mean a tag always refers to the same image, so deployments are traceable. Scanning checks images for known vulnerabilities. `force_delete` lets teardown remove the repository even when it still holds images. |
| `jenkins.tf` | Jenkins EC2 server, security group, IAM role and instance profile, EKS access entry and policy association, and the `eks_api_from_jenkins` security group rule. | See [What Terraform creates for Jenkins](#what-terraform-creates-for-jenkins). The access entry grants edit rights in the `default` namespace only, which is enough for Helm and kubectl to deploy the app but not to change `kube-system` or cluster-wide settings. IMDSv2 (`http_tokens = "required"`) protects the instance credentials. |
| `github_oidc.tf` | A data source for the existing GitHub OIDC provider, the IAM role `tc2-eks-github-actions-ecr`, and an inline policy for ECR pushes. | OIDC gives GitHub Actions temporary credentials with no stored AWS keys. The trust policy limits the role to the `gitops` branch and accepts both the standard and the immutable-ID subject formats. Using a data source means `terraform destroy` leaves the provider, which came from an earlier project, in place. |
| `outputs.tf` | `cluster_name`, `aws_region`, `ecr_repository_url`, `configure_kubectl`, `jenkins_public_ip`, `jenkins_url`, `github_actions_role_arn`. | Prints the values needed for the next steps. |

## Scaling design

| Requirement | Implementation |
|---|---|
| 1 node always running, scalable to 4 nodes | `node_min_size = 1`, `node_desired_size = 1`, `node_max_size = 4` in `variables.tf`, used by the managed node group in `eks.tf`. |
| Node instance type `t3.small` | `node_instance_type = "t3.small"`. |
| Cluster Autoscaler adds and removes nodes | Node group tags `k8s.io/cluster-autoscaler/enabled` and `k8s.io/cluster-autoscaler/tc2-eks = owned`, plus the Cluster Autoscaler Helm release with Pod Identity. It adds a node when pods are `Pending` because no node has room, and removes nodes that stay underused. |
| HPA scales at 50% CPU or 50% memory | `hpa.yaml` with `targetCPUUtilizationPercentage: 50` and `targetMemoryUtilizationPercentage: 50`. Metrics Server provides the usage data. |
| Up to 3 pods per node, so 12 pods at most | `maxReplicas: 12` (3 pods x 4 nodes), `minReplicas: 1`. Each pod requests `50m` CPU and `64Mi` memory. |
| Pods spread across nodes | `topologySpreadConstraints` on `kubernetes.io/hostname` with `maxSkew: 1` and `whenUnsatisfiable: ScheduleAnyway`. |
| Enough pod IPs and pod slots per node | VPC CNI prefix delegation and `maxPods: 110`. |

The HPA scales pods, and Cluster Autoscaler scales nodes. When the HPA adds pods that don't fit on the current nodes, those pods stay `Pending`, and Cluster Autoscaler adds a node for them.

## Security notes

- **No secrets in Git.** `.gitignore` excludes `*.tfvars`, state files, plan files, `.terraform/`, `.env` files, and key files. The ECR URL is passed to Helm with `--set` for the Jenkins path, so `values.yaml` keeps a placeholder.
- **No static AWS keys.** Jenkins uses an EC2 instance role, the controllers use EKS Pod Identity, and GitHub Actions uses OIDC. All of them receive short-lived credentials.
- **Least privilege.** Jenkins can edit only the `default` namespace. GitHub Actions can push only to the `hello-world` ECR repository. The GitHub tokens are fine-grained, read-only, and limited to this repository, and Jenkins and Argo CD each have their own.
- **Network limits.** The Jenkins security group allows SSH and port 8080 only from your IP. The EKS API rule allows only the Jenkins security group. Nodes run in private subnets. The Argo CD UI is reached only through `kubectl port-forward`.
- **Hardened containers.** The image runs as the non-root `node` user. The chart sets `runAsNonRoot`, `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, and drops all Linux capabilities.
- **Hardened images and servers.** ECR tags are immutable and images are scanned on push. The Jenkins disk is encrypted, and IMDSv2 is required.
- **Private details.** Blur your AWS account ID and public IPs in screenshots. This README uses placeholders such as `<ACCOUNT_ID>`, `<YOUR_IP>/32`, and `<ECR_REPOSITORY_URL>`. The `values-gitops.yaml` file on the `gitops` branch contains the ECR repository URL, which includes the account ID. An account ID isn't a secret, but keep the repository private.

## Troubleshooting

| Problem | Cause and fix |
|---|---|
| `docker login` to ECR returns `400 Bad Request` in Windows PowerShell | The pipe to `--password-stdin` changes the encoding in PowerShell 5.1. Use `docker login --username AWS --password (aws ecr get-login-password --region us-east-1) $REGISTRY`. |
| `terraform output` says `Output "..." not found` | The output block isn't saved, or `apply` hasn't run since it was added. Check the file, then plan and apply. |
| `kubectl get nodes` shows `PODS` of 11 instead of 110 | The `maxPods: 110` node configuration didn't reach the node. The HPA can't reach 12 pods in that state, so fix it before continuing. |
| Jenkins deploy fails because it can't reach the EKS API | Jenkins needs the `eks_api_from_jenkins` rule in `jenkins.tf`, which allows port 443 from the Jenkins security group to the cluster security group. Make sure it is applied. |
| `sudo cloud-init status --wait` fails with `PermissionError` | Run it with `sudo`. |
| Jenkins: `permission denied` on `/var/run/docker.sock` | On the Jenkins server, run `sudo systemctl restart jenkins`, then build again. |
| Jenkins: `Unauthorized` or `Forbidden` from kubectl or Helm | The EKS access entry may still be propagating. Wait 30 seconds and retry, and check the access entry. |
| Can't find **Disable Project** in Jenkins | Open the job, click **Configure**, turn off the **Enabled** toggle at the top right, and click **Save**. |
| `helm upgrade --install argocd ...` says it can't open `argocd/values-argocd.yaml` | You are inside the `argocd` folder. Run `cd ..` and try again from the repository root. |
| Argo CD: `Invalid username or token` for the repository | The token in the Secret is wrong or wasn't pasted. Check the token's repository access and **Contents: Read-only** permission, delete the Secret with `kubectl delete secret repo-techchallenge2 -n argocd`, and create it again, pasting with a right-click. |
| Argo CD app is **Degraded**, caused by the HPA | Usually timing: the HPA has no metrics for the first minute or two. Wait, then click **Refresh**. If it stays degraded, check `kubectl get pods -n gitops` and `kubectl describe hpa -n gitops`. |
| GitOps pod shows `InvalidImageName` | `values-gitops.yaml` still has `REPLACE_WITH_ECR_REPOSITORY_URL`. Set the real ECR URL, commit, and push to `gitops`. |
| GitHub Actions: `Not authorized to perform sts:AssumeRoleWithWebIdentity` | Check that the repository variable is named `AWS_ROLE_ARN` under **Variables**, that the run is on `gitops`, and that the role exists. |
| `git push` to `gitops` is rejected (non-fast-forward) | The bot committed a tag update after your last pull. Run `git pull --rebase origin gitops`, then push again. |
| Pods stuck in `Pending` | The node may be full. Wait 2 to 3 minutes for Cluster Autoscaler to add a node. If it stays pending, run `kubectl describe pod <POD_NAME> -n <NAMESPACE>` and read the Events. |
| Teardown ends with `DependencyViolation` | An ALB, target group, or `k8s-` security group is still using the VPC. Don't delete the state bucket. Finish removing the apps and wait for the load balancer checks to come back empty, then destroy again. |
| Applying a saved destroy plan prints `Apply complete!` instead of `Destroy complete!` | Expected. `terraform apply destroy.tfplan` reports `Apply complete! Resources: 0 added, 0 changed, N destroyed.` |

## Cost

While everything is running, the stack costs about **$8 a day** in `us-east-1`:

| Resource | Approximate cost |
|---|---|
| EKS control plane | $0.10 per hour |
| NAT gateway | $0.045 per hour, plus data processing |
| `t3.small` nodes | about $0.02 per hour each, 1 to 4 nodes |
| Jenkins `t3.medium` | about $0.04 per hour |
| ALBs | about $0.0225 per hour each, plus usage (one per app) |

Prices are approximate. Check the AWS pricing pages for current rates. Tear everything down when you are done, and check **Billing and Cost Management** the next day.

## Teardown

The order matters. Controllers inside the cluster create the ALBs, and Terraform doesn't know about them. If an ALB is still there when Terraform deletes the VPC, the destroy fails. So remove the apps first, wait for their ALBs to disappear, and only then destroy.

### 1. Stop Jenkins from redeploying

1. Work from the repository root. Either branch works, because both have the same `terraform` folder.
2. If the Argo CD port-forward is running, stop it with `Ctrl+C`.
3. Confirm kubectl can reach the cluster:

   ```powershell
   kubectl get nodes
   helm list -A
   kubectl get ingress -A
   ```

4. Open Jenkins:

   ```powershell
   terraform -chdir=terraform output jenkins_url
   ```

5. Open `hello-world-pipeline`. If a build is running, wait for it to finish.
6. Click **Configure**, turn off the **Enabled** toggle at the top right, and click **Save**. Some versions show a **Disable Project** button instead.

### 2. Remove the GitOps app

1. Delete the Argo CD Application so it can't recreate the app:

   ```powershell
   kubectl delete application hello-world-gitops -n argocd
   ```

   The Application has no resources finalizer, so this deletes only the Application. The app keeps running.
2. Delete the `gitops` namespace, which removes the app and its Ingress. The Load Balancer Controller then deletes the GitOps ALB:

   ```powershell
   kubectl delete namespace gitops
   ```

### 3. Remove the Jenkins app

```powershell
helm uninstall hello-world --namespace default
```

### 4. Wait until both ALBs are gone

Leave the Load Balancer Controller running. It is what deletes the ALBs.

1. Check that no Ingresses remain:

   ```powershell
   kubectl get ingress -A
   ```

2. Wait about 3 minutes.
3. Check load balancers, target groups, and the controller's security groups. Each command should print nothing:

   ```powershell
   aws elbv2 describe-load-balancers --region us-east-1 --query "LoadBalancers[].LoadBalancerName" --output text
   aws elbv2 describe-target-groups --region us-east-1 --query "TargetGroups[].TargetGroupName" --output text
   aws ec2 describe-security-groups --region us-east-1 --query "SecurityGroups[?starts_with(GroupName, 'k8s-')].GroupName" --output text
   ```

### 5. Review the destroy plan

1. Create the destroy plan:

   ```powershell
   terraform -chdir=terraform plan -destroy -out destroy.tfplan
   ```

2. Check that the summary says `Plan: 0 to add, 0 to change, N to destroy.`
3. Check that the plan does **not** include the `token.actions.githubusercontent.com` OIDC provider. The cluster's own `oidc.eks...` provider is managed by Terraform and is deleted, which is correct.

### 6. Destroy the infrastructure

1. Apply the reviewed destroy plan. It takes about 15 to 20 minutes.

   ```powershell
   terraform -chdir=terraform apply destroy.tfplan
   ```

2. Check that the output ends with `Apply complete! Resources: 0 added, 0 changed, N destroyed.`
3. If it fails, don't delete the state bucket or remove resources by hand. Read the error first.

### 7. Verify nothing is left

Each command should return nothing, an empty list, or a "not found" message, except the last one:

```powershell
aws eks list-clusters --region us-east-1
aws ec2 describe-instances --region us-east-1 --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" --query "Reservations[].Instances[].[InstanceId,State.Name]" --output text
aws elbv2 describe-load-balancers --region us-east-1 --query "LoadBalancers[].LoadBalancerName" --output text
aws ec2 describe-nat-gateways --region us-east-1 --filter "Name=state,Values=pending,available" --query "NatGateways[].NatGatewayId" --output text
aws ec2 describe-addresses --region us-east-1 --query "Addresses[].PublicIp" --output text
aws ecr describe-repositories --region us-east-1 --query "repositories[].repositoryName" --output text
aws ec2 describe-vpcs --region us-east-1 --query "Vpcs[?Tags[?Key=='Name' && Value=='tc2-eks-vpc']].VpcId" --output text
aws logs describe-log-groups --region us-east-1 --log-group-name-prefix /aws/eks/tc2-eks --query "logGroups[].logGroupName" --output text
aws iam list-open-id-connect-providers
```

The last command should still list `token.actions.githubusercontent.com` if it existed before this project.

### 8. Delete the state bucket

The bucket has versioning enabled, so every version must be deleted.

1. In the AWS console, open **S3** and select your state bucket.
2. Click **Empty**, type `permanently delete`, and click **Empty**.
3. Go back to the bucket list, select the bucket, click **Delete**, type the bucket name, and click **Delete bucket**.

From the command line instead, list every version with `aws s3api list-object-versions --bucket <STATE_BUCKET_NAME> --output json`, delete each entry under `Versions` and `DeleteMarkers` with `aws s3api delete-object --bucket <STATE_BUCKET_NAME> --key <KEY> --version-id <VERSION_ID>`, then run `aws s3api delete-bucket --bucket <STATE_BUCKET_NAME>`.

### 9. Clean up

1. On GitHub, revoke the Jenkins token and the `tc2-argocd-readonly` token under **Fine-grained tokens**.
2. Optionally, delete the `AWS_ROLE_ARN` repository variable.
3. Remove the deleted cluster from your kubeconfig. Find its context name, then delete the context and the cluster entry:

   ```powershell
   kubectl config get-contexts
   kubectl config delete-context <CONTEXT_NAME>
   kubectl config delete-cluster <CONTEXT_NAME>
   ```

4. Delete local plan files such as `terraform/tfplan` and `terraform/destroy.tfplan`.
5. Keep `terraform/terraform.tfvars` for the next run. It is ignored by Git.
6. Leave your EC2 key pair and the GitHub OIDC provider in place. This project didn't create them.
7. Check AWS Billing the next day to confirm the charges stopped.

## Author

Steven Burney (GitHub: [FlavaBox](https://github.com/FlavaBox))
