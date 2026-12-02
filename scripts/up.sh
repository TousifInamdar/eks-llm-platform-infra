#!/usr/bin/env bash
# Bring the whole platform up: Terraform (VPC + EKS) -> cluster add-ons -> guardrails -> LB Controller -> Ollama + Open WebUI -> ALB.
# Usage: AWS_PROFILE=llm-lab ./scripts/up.sh        (run from anywhere)
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")/.." && pwd)"
GITOPS_DIR="${GITOPS_DIR:-$INFRA_DIR/../eks-llm-platform-gitops}"
TF_DIR="$INFRA_DIR/envs/dev"
REGION="ap-southeast-2"
NS="llm"
# shellcheck source=/dev/null
source "$INFRA_DIR/scripts/versions.env"

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
pick() { # pick <repo/chart> <pinned-version>: echo pinned version, or the latest if empty
  if [ -n "$2" ]; then echo "$2"; else helm search repo "$1" -o json | jq -r '.[0].version'; fi
}

say "0/8 Preflight"
for t in terraform aws kubectl helm jq curl; do command -v "$t" >/dev/null || die "$t not installed"; done
[ -d "$GITOPS_DIR" ] || die "gitops repo not found at $GITOPS_DIR (set GITOPS_DIR)"
aws sts get-caller-identity --query Arn --output text || die "AWS credentials not working (AWS_PROFILE=llm-lab?)"
MY_IP="$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')"
TF_IP="$(sed -nE 's/^[[:space:]]*admin_cidr[[:space:]]*=[[:space:]]*"([0-9.]+)\/32".*/\1/p' "$TF_DIR/terraform.tfvars")"
echo "my IP: $MY_IP   admin_cidr in terraform.tfvars: ${TF_IP:-<not found>}/32"
[ "$MY_IP" = "$TF_IP" ] || die "IP mismatch: kubectl would time out. Update admin_cidr in envs/dev/terraform.tfvars to \"$MY_IP/32\"."

say "1/8 Terraform plan (VPC + EKS + add-ons + LB Controller IAM)"
terraform -chdir="$TF_DIR" init -input=false >/dev/null
terraform -chdir="$TF_DIR" plan -input=false -out=up.tfplan
read -r -p "Apply this plan? (yes/no) " ok; [ "$ok" = "yes" ] || die "aborted"
terraform -chdir="$TF_DIR" apply -input=false up.tfplan
rm -f "$TF_DIR/up.tfplan"
VPC_ID="$(terraform -chdir="$TF_DIR" output -raw vpc_id)"
CLUSTER="$(terraform -chdir="$TF_DIR" output -raw cluster_name)"

say "2/8 kubeconfig + nodes"
aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER"
kubectl wait --for=condition=Ready node --all --timeout=600s
kubectl get pods -n kube-system | grep -E 'NAME|ebs-csi' || true

say "3/8 Storage + guardrails (from git)"
kubectl apply -f "$GITOPS_DIR/storage/gp3-storageclass.yaml"
kubectl apply -f "$GITOPS_DIR/guardrails/namespace.yaml"
kubectl apply -f "$GITOPS_DIR/guardrails/"

say "4/8 Helm repos"
helm repo add otwld https://helm.otwld.com/ >/dev/null 2>&1 || true
helm repo add open-webui https://open-webui.github.io/helm-charts >/dev/null 2>&1 || true
helm repo add eks https://aws.github.io/eks-charts >/dev/null 2>&1 || true
helm repo update >/dev/null
V_LBC="$(pick eks/aws-load-balancer-controller "${LBC_CHART_VERSION:-}")"
V_OLLAMA="$(pick otwld/ollama "${OLLAMA_CHART_VERSION:-}")"
V_WEBUI="$(pick open-webui/open-webui "${OPEN_WEBUI_CHART_VERSION:-}")"
echo "chart versions -> LBC $V_LBC · ollama $V_OLLAMA · open-webui $V_WEBUI   (pin them in scripts/versions.env)"

say "5/8 AWS Load Balancer Controller (IAM via Pod Identity, created by Terraform)"
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system \
  --version "$V_LBC" \
  --set clusterName="$CLUSTER" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set region="$REGION" \
  --set vpcId="$VPC_ID"
kubectl -n kube-system rollout status deploy/aws-load-balancer-controller --timeout=300s

say "6/8 Ollama + Open WebUI"
helm upgrade --install ollama otwld/ollama -n "$NS" --version "$V_OLLAMA" -f "$GITOPS_DIR/apps/ollama/values.yaml"
helm upgrade --install open-webui open-webui/open-webui -n "$NS" --version "$V_WEBUI" -f "$GITOPS_DIR/apps/open-webui/values.yaml"
kubectl -n "$NS" rollout status deploy/ollama --timeout=900s          # first start pulls the model (~1 GB via NAT)
kubectl -n "$NS" rollout status statefulset/open-webui --timeout=600s

say "7/8 ALB Ingress (inbound-cidrs = my IP only; the repo keeps __MY_IP__)"
sed "s/__MY_IP__/$MY_IP/" "$GITOPS_DIR/apps/open-webui/ingress.yaml" | kubectl apply -f -
ADDR=""
for _ in $(seq 1 60); do
  ADDR="$(kubectl -n "$NS" get ingress open-webui -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  [ -n "$ADDR" ] && break; sleep 10
done
[ -n "$ADDR" ] || { kubectl -n "$NS" describe ingress open-webui | tail -15; die "no ALB address after 10 min (see events above)"; }

say "8/8 Done"
kubectl -n "$NS" get pods,pvc
echo
echo "Open WebUI: http://$ADDR   (DNS + target health can take 1-3 more minutes)"
echo "Ollama API: kubectl -n $NS port-forward svc/ollama 11434:11434"
echo "Cost runs while it's up. Tear down with: ./scripts/down.sh"
