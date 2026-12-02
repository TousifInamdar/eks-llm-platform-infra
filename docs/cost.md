# What this cost (homelab)

Source: AWS Cost Explorer, **1–30 Nov 2026**, monthly, grouped by service, **credits excluded** (so these are real usage charges before credits). Region: ap-southeast-2 only.

| Service | Nov 2026 (USD) |
|---|---|
| Amazon Elastic Kubernetes Service | TBD |
| Amazon EC2 (instances) | TBD |
| EC2 – Other (NAT gateway, EBS, data processing) | TBD |
| Elastic Load Balancing | TBD |
| Amazon S3 (state bucket) | TBD |
| Other | TBD |
| **Total before credits** | **TBD** |
| Credits applied | TBD |
| **Paid** | **TBD** |

## How it stayed small
- Everything was **destroyed every night** (`down.sh` + a 9-point leftover check), and whenever I was away for more than ~2 hours.
- One NAT gateway instead of one per AZ; no control-plane logs; free-tier-eligible m7i-flex.large nodes.
- A $15 budget alert (credits excluded) on the account.

## What drives the bill when it's up
- The **EKS control plane** and the **NAT gateway** charge per hour whether or not anything runs, plus NAT data processing per GB (model pulls go through it).
- Nodes per hour, and the **ALB** per hour once the Ingress exists.
