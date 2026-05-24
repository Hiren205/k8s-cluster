# ================================================================
# COMPLETE DEPLOYMENT GUIDE — Express CRUD → EKS Fargate
# ================================================================
# Prerequisites to install on your machine:
#   - AWS CLI        https://aws.amazon.com/cli/
#   - eksctl         https://eksctl.io/
#   - kubectl        https://kubernetes.io/docs/tasks/tools/
#   - Docker Desktop https://www.docker.com/products/docker-desktop/
#   - Helm           https://helm.sh/docs/intro/install/
# ================================================================

# ── Set these once ────────────────────────────────────────────────
export AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export AWS_REGION=ap-south-1        # Mumbai — closest to India
export CLUSTER_NAME=crud-demo
export ECR_REPO=crud-app
export IMAGE_TAG=latest


# ================================================================
# STEP 1 — Configure AWS CLI
# ================================================================

# Enter: Access Key, Secret Key, Region (ap-south-1), output (json)


# ================================================================
# STEP 2 — Create ECR Repository & Push Docker Image
# ================================================================

# 2a. Create repo
aws ecr create-repository \
  --repository-name $ECR_REPO \
  --region $AWS_REGION

# 2b. Build image
docker build -t $ECR_REPO:$IMAGE_TAG .

# 2c. Login to ECR
aws ecr get-login-password --region $AWS_REGION | \
  docker login --username AWS \
  --password-stdin $AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com

# 2d. Tag and push
docker tag $ECR_REPO:$IMAGE_TAG \
  $AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPO:$IMAGE_TAG

docker push \
  $AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPO:$IMAGE_TAG


# ================================================================
# STEP 3 — Create EKS Cluster with Fargate
# ================================================================
# This takes ~15 minutes. Uses Fargate only = no EC2 worker nodes.

eksctl create cluster \
  --name $CLUSTER_NAME \
  --region $AWS_REGION \
  --fargate \
  --version 1.34  

# Verify cluster
kubectl get nodes    # Will show fargate nodes after pods are scheduled


# ================================================================
# STEP 4 — Create Fargate Profile for our namespace
# ================================================================
eksctl create fargateprofile \
  --cluster $CLUSTER_NAME \
  --region $AWS_REGION \
  --name crud-app-profile \
  --namespace crud-app


# ================================================================
# STEP 5 — Install AWS Load Balancer Controller (for ALB Ingress)
# ================================================================

# 5a. Create IAM policy
curl -o iam_policy.json \
  https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v2.14.1/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://iam_policy.json

# 5b. Create OIDC provider for the cluster
eksctl utils associate-iam-oidc-provider \
  --region $AWS_REGION \
  --cluster $CLUSTER_NAME \
  --approve

# 5c. Create service account for LB controller
eksctl create iamserviceaccount \
  --cluster $CLUSTER_NAME \
  --namespace kube-system \
  --name aws-load-balancer-controller \
  --attach-policy-arn \
    arn:aws:iam::$AWS_ACCOUNT_ID:policy/AWSLoadBalancerControllerIAMPolicy \
  --override-existing-serviceaccounts \
  --approve \
  --region $AWS_REGION

# 5d. Install via Helm
helm repo add eks https://aws.github.io/eks-charts
helm repo update

helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName=$CLUSTER_NAME \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set region=$AWS_REGION \
  --set vpcId=$(aws eks describe-cluster \
    --name $CLUSTER_NAME \
    --region $AWS_REGION \
    --query "cluster.resourcesVpcConfig.vpcId" \
    --output text)

# Verify controller is running
kubectl get deployment -n kube-system aws-load-balancer-controller


# ================================================================
# STEP 6 — Update deployment.yaml with your ECR image URI
# ================================================================
# In k8s/deployment.yaml, replace this line:
#   image: YOUR_AWS_ACCOUNT_ID.dkr.ecr.YOUR_REGION.amazonaws.com/crud-app:latest
# With:
#   image: <YOUR_AWS_ACCOUNT_ID>.dkr.ecr.ap-south-1.amazonaws.com/crud-app:latest

# Quick sed replacement:
sed -i "s|YOUR_AWS_ACCOUNT_ID.dkr.ecr.YOUR_REGION|$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION|g" \
  k8s/deployment.yaml


# ================================================================
# STEP 7 — Deploy to Kubernetes
# ================================================================
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/deployment.yaml
kubectl apply -f k8s/service.yaml
kubectl apply -f k8s/ingress.yaml

# Watch pod come up (takes ~60–90s on Fargate cold start)
kubectl get pods -n crud-app -w

# Check ingress (wait 2–3 min for ALB to provision)
kubectl get ingress -n crud-app


# ================================================================
# STEP 8 — Get your public URL & Test
# ================================================================

# Get ALB DNS name
export ALB_URL=$(kubectl get ingress crud-app-ingress \
  -n crud-app \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

echo "Your app is at: http://$ALB_URL"

# ── Test all CRUD endpoints ───────────────────────────────────────

# Root
curl http://$ALB_URL/

# CREATE
curl -X POST http://$ALB_URL/items \
  -H "Content-Type: application/json" \
  -d '{"name":"iPhone 15","description":"Apple smartphone"}'

# READ ALL
curl http://$ALB_URL/items

# READ ONE
curl http://$ALB_URL/items/1

# UPDATE
curl -X PUT http://$ALB_URL/items/1 \
  -H "Content-Type: application/json" \
  -d '{"name":"iPhone 15 Pro"}'

# DELETE
curl -X DELETE http://$ALB_URL/items/1

# Health check
curl http://$ALB_URL/health


# ================================================================
# USEFUL DEBUG COMMANDS
# ================================================================

# View pod logs
kubectl logs -n crud-app -l app=crud-app -f

# Describe pod (to debug Fargate scheduling)
kubectl describe pod -n crud-app

# Describe ingress (to debug ALB)
kubectl describe ingress crud-app-ingress -n crud-app

# Check LB controller logs
kubectl logs -n kube-system \
  -l app.kubernetes.io/name=aws-load-balancer-controller


# ================================================================
# ESTIMATED MONTHLY COST (ap-south-1 / Mumbai)
# ================================================================
# EKS Cluster control plane:  ~$72/month
# Fargate (0.25 vCPU, 0.5GB): ~$8/month  (1 pod, 24x7)
# ALB:                         ~$16/month
# ECR storage:                 ~$0.10/month
# ─────────────────────────────────────────────────────────────────
# TOTAL ESTIMATE:              ~$96/month
#
# 💡 COST TIP: Delete the cluster after the demo!
#    eksctl delete cluster --name $CLUSTER_NAME --region $AWS_REGION
# ================================================================