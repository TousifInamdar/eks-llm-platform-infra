# eks-llm-platform · infra

Terraform for a **self-hosted LLM platform on AWS EKS** (Ollama + Open WebUI), built in my **homelab** (personal AWS account) to learn and demonstrate EKS end to end. Everything is written by hand: my own VPC and EKS modules, no community modules, so every resource and every ordering decision is something I can explain.

> Kubernetes manifests, Helm values, benchmark results and the breaks log live in the companion repo **eks-llm-platform-gitops**.

## Architecture

```mermaid
flowchart LR
  user([Me, one IP /32]) -->|HTTP| alb[ALB<br/>public subnets]
  user -->|kubectl, public endpoint<br/>locked to my IP| api[EKS control plane]
  subgraph vpc[VPC 10.0.0.0/16 · ap-southeast-2]
    subgraph pub[Public subnets 2a/2b · /24]
      alb
      nat[NAT gateway<br/>2a only]
    end
    subgraph priv[Private subnets 2a/2b · /20]
      n1[node 2a<br/>m7i-flex.large]
      n2[node 2b<br/>m7i-flex.large]
    end
  end
  alb -->|target-type ip<br/>straight to pod IPs| n1 & n2
  n1 & n2 -->|image + model pulls| nat --> igw([Internet])
  api -.->|control-plane ENIs| priv
```

| Layer | What | Where |
|---|---|---|
| State | S3 bucket, versioned, encrypted, `prevent_destroy`, **S3-native locking** (`use_lockfile`, no DynamoDB) | `bootstrap/`, `envs/dev/backend.tf` |
| Network | VPC, 2 AZs, public /24 + private /20 per AZ, IGW, **one** NAT, route tables, locked default SG, subnet tags for the LB Controller | `modules/vpc/` |
| Cluster | EKS (API auth mode, private + public endpoint limited to my IP, `bootstrap_self_managed_addons = false`) | `modules/eks/cluster.tf` |
| Nodes | Managed node group, 2× m7i-flex.large, AL2023, private subnets | `modules/eks/nodes.tf` |
| Add-ons | vpc-cni + pod-identity agent **before** nodes; kube-proxy, coredns **after**; EBS CSI **after kube-proxy + coredns**; metrics-server | `modules/eks/addons.tf` |
| IAM | cluster role, node role, EBS CSI + LB Controller roles via **EKS Pod Identity** (one ServiceAccount each) | `modules/eks/iam.tf`, `lb_controller.tf` |

## Design choices (and their trade-offs)

| Choice | Why | Trade-off / production alternative |
|---|---|---|
| Own VPC + EKS modules | Every resource and dependency is visible and explainable | More code to own than `terraform-aws-modules/eks` |
| Single NAT in 2a | Cost | 2a outage = no egress for **both** AZs (one shared private route table). Prod: NAT + route table per AZ |
| Private /20s, public /24s | VPC CNI gives every pod a VPC IP | Public subnets only hold the ALB and NAT |
| Public endpoint, my IP /32 only | `kubectl` from my laptop without a VPN | IP changes → `kubectl` times out (checked by `up.sh`). Prod: private endpoint + VPN/bastion |
| Add-on ordering with `depends_on` | EBS CSI crash-looped when created in parallel with kube-proxy/CoreDNS (breaks log B-01) | `plan` can't test ordering; a fresh apply can |
| Pod Identity, not IRSA / node role | Least privilege per ServiceAccount, no OIDC provider to manage | Node role still holds the CNI policy (prod: move it to Pod Identity) |
| No control-plane logs, AWS-owned keys for secrets | Lab, destroyed nightly | Prod: api/audit/authenticator logs, customer-managed KMS for secrets |
| Region locked to Sydney (variable validation) | The account's SCPs deny every other region | — |

## Run it

```bash
export AWS_PROFILE=llm-lab
cp envs/dev/example.tfvars envs/dev/terraform.tfvars   # then set admin_cidr to "$(curl -s https://checkip.amazonaws.com)/32"
./scripts/up.sh      # Terraform + kubeconfig + storage/guardrails + LB Controller + Ollama + Open WebUI + ALB
./scripts/down.sh    # safe teardown + 9-point leftover check
```

`bootstrap/` is applied once (local state, back up `bootstrap/terraform.tfstate`). Chart versions are pinned in `scripts/versions.env`.

**Teardown order matters.** The ALB and the EBS volumes are created by controllers through the AWS API, so they are **not in Terraform state**. `down.sh` deletes the Ingress and PVCs while the LB Controller and EBS CSI driver are still running, waits until AWS confirms they're gone, and only then runs `terraform destroy`.

## Results (homelab)

- CPU limit × threads benchmark for Ollama on these nodes: see the gitops repo, `docs/results/` and its README.
- Things that broke and how I found them: gitops repo, `docs/breaks.md` (B-01 … B-04).
- What it cost: [`docs/cost.md`](docs/cost.md).

## In production I would…

- Run **3 AZs**, a **NAT gateway + private route table per AZ**, and an **S3 gateway endpoint** (free S3 traffic, less NAT).
- Use a **private-only API endpoint** behind VPN/SSO; enable **control-plane logs** (api, audit, authenticator) and **VPC flow logs**.
- Envelope-encrypt Kubernetes secrets with a **customer-managed KMS key**.
- Use a **launch template** (IMDSv2 hop limit 1, custom tags), or **Karpenter** for right-sized, AZ-aware capacity.
- Move the **CNI policy** off the node role into Pod Identity.
- Plan/apply from **CI with OIDC** (no long-lived keys), with `fmt` / `validate` / `plan` on every PR.
- Serve HTTPS (ACM) on the ALB, with WAF, instead of HTTP to one IP.

## Account constraints

Free-plan account inside an AWS-owned organization: SCPs allow only **ap-southeast-2**; IAM users can't get console passwords (console = root + MFA; CLI = an IAM user's access key). Instance type m7i-flex.large is free-tier eligible; it is **1 physical core + hyperthreading** ("2 vCPU"), which shaped the benchmark results.
