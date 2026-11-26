# Odoo 18 platform on self-managed Kubernetes (DigitalOcean droplets)

This is the same platform as the EKS setup in the repository root: Odoo 18,
PostgreSQL, MinIO, Keycloak, Prometheus and Grafana. Here it runs on a
Kubernetes cluster that you run yourself on DigitalOcean droplets: 2 control
planes and 4 workers, sized for about **10 concurrent users**.

Jenkins builds the Odoo image (with the modules from `addons/`) and pushes it to
a private registry. It then pulls that image back and deploys it by digest.

```
                       Internet
                           │ 80/443
                 ┌─────────▼──────────┐          ┌────────────────────┐
                 │ DO Load Balancer   │          │ DO Load Balancer   │◀── kubectl / Jenkins
                 │ (ingress, TCP +    │          │ (API, TCP 6443,    │    (allow-listed IPs)
                 │  PROXY protocol)   │          │  IP allow-list)    │
                 └─────────┬──────────┘          └─────────┬──────────┘
          NodePort 30080/30443                             │
   ┌───────────────────────┼─────────── VPC 10.20.0.0/16 ──┼───────────────────────────────────────┐
   │  ┌────────────┐ ┌─────▼──────┐ ┌────────────┐ ┌──────────────┐   ┌───────────┐  ┌───────────┐ │
   │  │ worker-1   │ │ worker-2   │ │ worker-3   │ │ worker-4     │   │ cp-1      │  │ cp-2      │ │
   │  │ Traefik    │ │ Odoo+nginx │ │ PostgreSQL │ │ Prometheus   │   │ etcd      │  │ etcd      │ │
   │  │ Odoo       │ │ Keycloak   │ │ MinIO      │ │ Grafana      │   │ apiserver │  │ apiserver │ │
   │  │ HAProxy ───┼─┼────────────┼─┼────────────┼─┼──────────────┼──▶│           │  │           │ │
   │  └────────────┘ └────────────┘ └────────────┘ └──────────────┘   └───────────┘  └───────────┘ │
   │        Calico (VXLAN) · DigitalOcean CSI (Volumes) · cert-manager (Let's Encrypt)             │
   └───────────────────────────────────────────────────────────────────────────────────────────────┘
          Jenkins ──push──▶ DigitalOcean Container Registry (private) ◀──pull── nodes (regcred)
```

(The placement is only an example; the scheduler decides where pods run.)

## What is different from the EKS version

| Concern | EKS (repository root) | DigitalOcean (this folder) |
|---|---|---|
| Cluster | EKS (managed) | kubeadm on droplets: `terraform/` + `ansible/` |
| Control plane HA | AWS | 2 control planes with stacked etcd (see the warning below) |
| Ingress | AWS Load Balancer Controller (ALB) | Traefik on NodePorts behind a DigitalOcean Load Balancer |
| TLS | ACM certificate on the ALB | cert-manager + Let's Encrypt (HTTP-01) |
| Volumes | EBS CSI, `gp3` | DigitalOcean CSI, `do-block-storage-retain` |
| Registry | ECR | DigitalOcean Container Registry (any private registry works) |
| Jenkins auth | AWS IAM | Kubeconfig file credential plus registry username/password |
| Sticky sessions | ALB cookie | Traefik cookie, plus an nginx sidecar in the Odoo pod so `/websocket` uses the same cookie |

Both setups share `docker/`, `addons/`, `helm/odoo-platform/` and `scripts/`.
Use `digitalocean/Jenkinsfile` for this cluster and the root `Jenkinsfile` for EKS.

> **2 control planes:** etcd needs a majority of its members to work. With 2
> members, losing **either** control plane stops the Kubernetes API until it
> returns. Pods that are already running keep serving users, but nothing can
> be deployed, rescheduled or scaled. This setup is no more tolerant of a
> control-plane failure than a single control plane is. To survive the loss
> of one control plane, set `control_plane_count = 3` in `terraform.tfvars`
> (about $24/month more). Everything else works unchanged.

## Sizing for 10 concurrent users

| Node | Count | Droplet | Allocatable (about) |
|---|---|---|---|
| Control plane | 2 | `s-2vcpu-4gb` | Tainted, so only cluster components run there |
| Worker | 4 | `s-4vcpu-8gb` | 4 × (~3.8 vCPU, ~7 GiB) |

| Workload | Replicas | Requests per replica | Notes |
|---|---|---|---|
| Odoo (+ nginx sidecar) | 2 | 0.5 CPU / 1.5 GiB | 3 workers per pod. One worker serves about 6 users, so 6 workers leave headroom for 10. |
| PostgreSQL 16 | 1 | 0.5 CPU / 1 GiB | 20 GiB volume, nightly `pg_dump` to MinIO |
| Keycloak 26 | 2 | 0.25 CPU / 1 GiB | |
| MinIO | 1 | 0.1 CPU / 0.5 GiB | 50 GiB volume |
| Prometheus, Grafana, Alertmanager | 1 each | ~0.7 CPU / 2.5 GiB in total | 20 GiB of metrics |
| Traefik | 2 | 0.1 CPU / 128 MiB | |

That totals about 10 GiB of memory requests on 28 GiB of worker capacity. If one
worker fails, its pods fit on the other three.

To add users, raise `odoo.workers` or `odoo.replicas` in
`environments/prod/values.yaml`, or set `odoo.autoscaling.enabled: true`
(metrics-server is installed). Add workers with `worker_count`.

**Approximate cost** at DigitalOcean list prices (check current pricing):

| Item | Monthly |
|---|---|
| 2 control planes | ~$48 |
| 4 workers | ~$192 |
| 2 load balancers | ~$24 |
| ~100 GiB of volumes | ~$10 |
| Basic registry plan | ~$5 |
| **Total** | **~$280** |

## Repository layout (this folder)

```
digitalocean/
  terraform/                 VPC, droplets, firewall, 2 load balancers, container registry, Ansible inventory
  ansible/site.yml           kubeadm cluster: containerd, kubelet, HAProxy, Calico, joins
  cluster/install-addons.sh  DigitalOcean CSI, metrics-server, Traefik, cert-manager + ClusterIssuers
  cluster/create-jenkins-kubeconfig.sh   ServiceAccount + kubeconfig for Jenkins
  environments/prod/values.yaml          app values (domains, sizes, Traefik, TLS, pull secret)
  monitoring/                kube-prometheus-stack values for this cluster
  Jenkinsfile                build -> push -> pull latest -> deploy -> smoke test
```

## 1. Create the infrastructure (Terraform)

Requirements on your machine: `terraform` 1.6+, `ansible-core` 2.15+,
`kubectl`, `helm` 3, `envsubst` (gettext), and an SSH key added to your
DigitalOcean account.

```bash
export DIGITALOCEAN_TOKEN=<api token with read/write scope>
```

```bash
cd digitalocean/terraform
```

```bash
cp terraform.tfvars.example terraform.tfvars
```

Edit `terraform.tfvars`. Set `ssh_key_fingerprints`, `admin_cidrs` (your IP),
`api_allowed_cidrs` (your IP and the Jenkins agent's public IP) and
`registry_name`. If the account already has a container registry, set
`create_registry = false` and `registry_name` to that registry's name.

```bash
terraform init
```

```bash
terraform apply
```

This writes `../ansible/inventory.ini`. Note the outputs
`api_load_balancer_ip`, `ingress_load_balancer_ip` and `registry_endpoint`.

For team use, store the state remotely (for example in a DigitalOcean Spaces
bucket through the `s3` backend). Don't keep it only on a laptop.

## 2. Install Kubernetes (Ansible)

```bash
cd ../ansible
```

```bash
ansible-playbook site.yml
```

The playbook:
- prepares all six droplets: swap off, kernel settings, containerd 2.x, and kubelet/kubeadm/kubectl 1.36 (held at that version);
- runs `kubeadm init` on `cp-1` and installs Calico (VXLAN);
- joins `cp-2` as a second control plane, then joins the 4 workers;
- writes `ansible/artifacts/admin.conf`, a cluster-admin kubeconfig whose server is the API load balancer.

How nodes reach the API server: every node uses `k8s-api.internal:6443`.
- On control planes, that name resolves to the node's own API server.
- On workers, it resolves to a local HAProxy that balances across all control planes over the VPC.
- The public API load balancer serves only outside clients (you and Jenkins). It is allow-listed by IP.

The playbook is idempotent. Re-run it after raising `worker_count` to join new workers.

## 3. Install the cluster add-ons

```bash
export KUBECONFIG=$PWD/artifacts/admin.conf
```

```bash
kubectl get nodes
```

```bash
DIGITALOCEAN_TOKEN=<token> ACME_EMAIL=ops@example.com ../cluster/install-addons.sh
```

This installs:
- the **DigitalOcean CSI driver** (it stores the token in `kube-system/digitalocean` so it can create volumes);
- **metrics-server**;
- **Traefik** (NodePorts 30080/30443, redirect to HTTPS, PROXY protocol from the load balancer);
- **cert-manager**, with the `letsencrypt-prod` and `letsencrypt-staging` ClusterIssuers.

If you changed `vpc_cidr` in Terraform, update `proxyProtocol.trustedIPs` in
`cluster/traefik-values.yaml` first.

## 4. DNS

Create A records pointing at `ingress_load_balancer_ip` for:
- the Odoo host
- the Keycloak host
- the Grafana host

Let's Encrypt can only issue certificates after these records resolve.

## 5. Jenkins

1. Create a kubeconfig for Jenkins and upload it:

   ```bash
   ../cluster/create-jenkins-kubeconfig.sh <api_load_balancer_ip> jenkins-kubeconfig.yaml
   ```

   In Jenkins: *Manage Jenkins → Credentials → Add → Secret file*, ID `do-k8s-kubeconfig`. Delete the local file afterwards.
2. Add the registry credentials. In DigitalOcean, under *API → Tokens*, create:
   - a token with `registry` read/write scope. Add it as *Username with password*, ID `do-registry`, with the token as **both** username and password.
   - optionally, a read-only registry token for the cluster's image pulls, ID `do-registry-pull`. Pass it as `REGISTRY_PULL_CREDENTIALS_ID`.
3. Agent tools: `docker` (with `buildx`), `kubectl`, `helm` 3, `jq`, `git`. The agent's public IP must be in `api_allowed_cidrs`.
4. Edit `environments/prod/values.yaml`:
   - set the domains and `keycloak.grafanaUrl`
   - in `monitoring/kube-prometheus-stack-values.yaml`, set the Grafana host and the Keycloak URLs
   - commit the changes
5. Create a **Pipeline** job:
   - *Pipeline script from SCM*, pointing at this repository
   - **Script Path: `digitalocean/Jenkinsfile`**

   Run it once so Jenkins loads the parameters. Then run it with `REGISTRY=<registry_endpoint>` (for example `registry.digitalocean.com/my-company-odoo`).

To deploy on every push, add a GitHub webhook or SCM polling to the job. To
deploy only after a manual check, turn on `REQUIRE_APPROVAL`.

### What the pipeline does

| Stage | What happens |
|---|---|
| Validate | Runs `helm lint` and `helm template` with this cluster's values. Computes the image tag `<git-sha>-<build>`. |
| Build & push images | Builds the Odoo image from `docker/odoo/Dockerfile` (OCA modules and your `addons/`). Pushes it as `<git-sha>-<build>` **and** `latest`. Builds MinIO from source only when its release is not in the registry yet. |
| Pull image | Runs `docker pull` on the image (`latest`, or `IMAGE_TAG`, when `BUILD_IMAGE` is off) and resolves its `sha256` digest. Deploys `repo:tag@sha256:…`, so every pod runs exactly that image even if `latest` moves later. |
| Connect to cluster | Runs `kubectl get nodes` with the kubeconfig credential. |
| Approve | Only for `REQUIRE_APPROVAL` or `destroy`. |
| Cluster prerequisites | Fails if the add-ons from step 3 are missing. |
| Secrets | Runs `scripts/create-secrets.sh` to create the platform secrets (same as on EKS). Creates or updates the `regcred` image pull secret. |
| Monitoring stack | Installs `kube-prometheus-stack` and the blackbox exporter with `digitalocean/monitoring/` values. |
| Deploy platform | Runs `helm upgrade --install` of `helm/odoo-platform`. The `odoo-init` Job creates or upgrades the database before the new pods roll out. |
| Smoke test | Checks Odoo health and the login page, Keycloak OIDC discovery and MinIO from inside an Odoo pod. |

**Redeploy without building:** set `BUILD_IMAGE` off. With `IMAGE_TAG` empty,
the pipeline deploys `latest`. Set `IMAGE_TAG` to an older `<git-sha>-<build>`
tag to roll back.

## Operations

- **Logging in, secrets, monitoring and alerts:** same as the EKS version. See the [root README](../README.md).
  - Namespace: `odoo-prod`.
  - MinIO console: `kubectl -n odoo-prod port-forward svc/minio 9001`.
- **Backups:**
  - PostgreSQL is dumped nightly to MinIO (`odoo-backups` bucket).
  - The MinIO data lives on a DigitalOcean Volume in the same cluster. Also take Volume snapshots (DigitalOcean console, or a `VolumeSnapshot` through the CSI driver), or copy the bucket to DigitalOcean Spaces with `mc mirror`.
  - The cluster itself can be rebuilt from this repository: Terraform, then Ansible, then the add-ons, then Jenkins.
- **Volumes** use `do-block-storage-retain`. Deleting a PVC keeps the DigitalOcean Volume, so delete unused volumes by hand.
- **Kubernetes upgrades:**
  1. Change `kubernetes_minor` in `ansible/group_vars/k8s.yml`.
  2. Upgrade one node at a time with `kubeadm upgrade` (see the Kubernetes docs). The playbook holds the packages, so they never upgrade by accident.
  3. Check that the DigitalOcean CSI driver release supports the new version (compatibility table in its README) and bump `DO_CSI_VERSION`.
- **Losing a worker:** its pods move to the other workers, and DigitalOcean Volumes reattach to the new node. Replace the droplet with `terraform apply -replace='digitalocean_droplet.worker[N]'` and re-run the playbook. First remove the old node with `kubectl delete node`.
- **Client IPs:** the load balancer adds a PROXY protocol header, and Traefik trusts it from the VPC and pod ranges. Odoo and Keycloak therefore see real client addresses through `X-Forwarded-For`. If you turn off PROXY protocol on the load balancer, remove `proxyProtocol` from `cluster/traefik-values.yaml` at the same time, or every request fails.

## Running without Jenkins

```bash
export KUBECONFIG=digitalocean/ansible/artifacts/admin.conf
```

```bash
REG=registry.digitalocean.com/<registry-name>
```

```bash
docker build -f docker/odoo/Dockerfile -t $REG/odoo:manual-1 . && docker push $REG/odoo:manual-1
```

```bash
docker build --build-arg MINIO_RELEASE=RELEASE.2025-10-15T17-29-55Z -t $REG/minio:RELEASE.2025-10-15T17-29-55Z docker/minio && docker push $REG/minio:RELEASE.2025-10-15T17-29-55Z
```

```bash
scripts/create-secrets.sh odoo-prod
```

```bash
kubectl -n odoo-prod create secret docker-registry regcred --docker-server=registry.digitalocean.com --docker-username=<token> --docker-password=<token>
```

```bash
KPS_VALUES=digitalocean/monitoring/kube-prometheus-stack-values.yaml scripts/install-monitoring.sh
```

```bash
VALUES_FILE=digitalocean/environments/prod/values.yaml MINIO_IMAGE=$REG/minio:RELEASE.2025-10-15T17-29-55Z scripts/deploy-app.sh prod $REG/odoo manual-1
```

```bash
scripts/smoke-test.sh odoo-prod
```
