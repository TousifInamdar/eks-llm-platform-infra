#!/usr/bin/env bash
# Tear everything down in the only safe order, then prove nothing is left.
# Things created by controllers (ALB, EBS volumes) are NOT in Terraform state, so they are deleted
# while their controllers are still running: Ingress -> ALB gone -> LB Controller -> apps -> PVCs -> volumes gone -> terraform destroy.
# Usage: AWS_PROFILE=llm-lab ./scripts/down.sh
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TF_DIR="$INFRA_DIR/envs/dev"
NS="llm"
TAG_FILTER="Name=tag:Project,Values=eks-llm-platform"

say() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
wait_empty() { # wait_empty <description> <command printing a JSON list>
  for _ in $(seq 1 60); do
    out="$(eval "$2")"; [ "$out" = "[]" ] && { echo "$1: gone"; return 0; }
    echo "$1 still present: $out"; sleep 10
  done
  die "$1 still present after 10 min"
}

say "0/6 Stop local port-forwards"
pkill -f "kubectl.*port-forward" 2>/dev/null || true

if kubectl get ns "$NS" >/dev/null 2>&1; then
  say "1/6 Delete Ingress first (the LB Controller deletes the ALB, target groups and SG rules, then removes the finalizer)"
  kubectl -n "$NS" delete ingress --all --wait=true --timeout=300s || true
  wait_empty "ALB" "aws elbv2 describe-load-balancers --query \"LoadBalancers[?contains(LoadBalancerName,'k8s-llm')].LoadBalancerName\" --output json"

  say "2/6 Uninstall the LB Controller (only now: nothing left for it to clean up)"
  helm uninstall aws-load-balancer-controller -n kube-system 2>/dev/null || true

  say "3/6 Uninstall apps, delete PVCs (the EBS CSI driver deletes the volumes: reclaimPolicy Delete)"
  helm uninstall open-webui -n "$NS" 2>/dev/null || true
  helm uninstall ollama -n "$NS" 2>/dev/null || true
  kubectl -n "$NS" delete pvc --all --wait=true --timeout=300s || true
  wait_empty "PVC volumes" "aws ec2 describe-volumes --filters $TAG_FILTER --query 'Volumes[].VolumeId' --output json"
else
  say "1-3/6 Cluster not reachable or namespace $NS absent: skipping Kubernetes cleanup"
fi

say "4/6 terraform destroy"
terraform -chdir="$TF_DIR" init -input=false >/dev/null
terraform -chdir="$TF_DIR" destroy -input=false

say "5/6 Leftover check (every line must be [])"
fail=0
check() { out="$(eval "$2")"; printf '%-22s %s\n' "$1" "$out"; [ "$out" = "[]" ] || fail=1; }
check "EKS clusters"      "aws eks list-clusters --query clusters --output json"
check "NAT gateways"      "aws ec2 describe-nat-gateways --filter Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output json"
check "Elastic IPs"       "aws ec2 describe-addresses --query 'Addresses[].PublicIp' --output json"
check "Available volumes" "aws ec2 describe-volumes --filters Name=status,Values=available --query 'Volumes[].VolumeId' --output json"
check "Available ENIs"    "aws ec2 describe-network-interfaces --filters Name=status,Values=available --query 'NetworkInterfaces[].NetworkInterfaceId' --output json"
check "Tagged VPCs"       "aws ec2 describe-vpcs --filters $TAG_FILTER --query 'Vpcs[].VpcId' --output json"
check "EKS log groups"    "aws logs describe-log-groups --log-group-name-prefix /aws/eks --query 'logGroups[].logGroupName' --output json"
check "Load balancers"    "aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName' --output json"
check "Target groups"     "aws elbv2 describe-target-groups --query 'TargetGroups[].TargetGroupName' --output json"

say "6/6 Result"
[ "$fail" = 0 ] && echo "Clean: nothing left running." || die "Something is left (see above). Delete it before you walk away."
