pipeline {
  agent any

  options {
    disableConcurrentBuilds()
    timeout(time: 15, unit: 'MINUTES')
    buildDiscarder(logRotator(numToKeepStr: '10'))
  }

  environment {
    PATH         = "/usr/local/bin:${env.PATH}"
    AWS_REGION   = 'us-east-1'
    CLUSTER_NAME = 'tc2-eks'
    ECR_REPO     = 'hello-world'
  }

  stages {
    stage('Prepare') {
      steps {
        script {
          env.AWS_ACCOUNT_ID = sh(
            script: 'aws sts get-caller-identity --query Account --output text',
            returnStdout: true
          ).trim()
          env.ECR_REGISTRY = "${env.AWS_ACCOUNT_ID}.dkr.ecr.${env.AWS_REGION}.amazonaws.com"
          env.IMAGE_REPO   = "${env.ECR_REGISTRY}/${env.ECR_REPO}"
          env.GIT_SHORT    = sh(
            script: 'git rev-parse --short=7 HEAD',
            returnStdout: true
          ).trim()
          env.IMAGE_TAG    = "${env.BUILD_NUMBER}-${env.GIT_SHORT}"
        }
        echo "Building and deploying ${env.IMAGE_REPO}:${env.IMAGE_TAG}"
      }
    }

    stage('Build Image') {
      steps {
        sh 'docker build -t "${IMAGE_REPO}:${IMAGE_TAG}" ./app'
      }
    }

    stage('Push to ECR') {
      steps {
        sh '''
          aws ecr get-login-password --region "${AWS_REGION}" \
            | docker login --username AWS --password-stdin "${ECR_REGISTRY}"
          docker push "${IMAGE_REPO}:${IMAGE_TAG}"
        '''
      }
    }

    stage('Deploy to EKS') {
      steps {
        sh '''
          aws eks update-kubeconfig --region "${AWS_REGION}" --name "${CLUSTER_NAME}"
          helm upgrade --install hello-world ./helm/hello-world \
            --namespace default \
            --set image.repository="${IMAGE_REPO}" \
            --set image.tag="${IMAGE_TAG}" \
            --wait \
            --timeout 5m
        '''
      }
    }

    stage('Verify') {
      steps {
        sh '''
          kubectl rollout status deployment/hello-world -n default --timeout=120s
          kubectl get pods,svc,ingress,hpa -n default
        '''
      }
    }
  }

  post {
    always {
      sh '''
        if [ -n "${IMAGE_REPO:-}" ] && [ -n "${IMAGE_TAG:-}" ]; then
          docker rmi "${IMAGE_REPO}:${IMAGE_TAG}" || true
        fi
        docker image prune -f || true
      '''
    }
    success {
      echo "Deployed ${env.IMAGE_REPO}:${env.IMAGE_TAG} to ${env.CLUSTER_NAME}."
    }
    failure {
      echo "Pipeline failed. Open Console Output for the failing stage and check the error."
    }
  }
}