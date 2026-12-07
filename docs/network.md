# Network

How the homelab is wired: three networks, the one inbound path into the cluster,
and how the cluster reaches storage.

![Homelab network](diagrams/network.png)

Source: [diagrams/network.html](diagrams/network.html) (self-contained HTML + SVG;
the PNG is its 2× export).

## Networks

| Network | Range | Notes |
|---|---|---|
| Internet | — | Cloudflare holds DNS and terminates TLS |
| Server LAN | 192.168.1.0/24 | Home router at `.1` forwards public :443 to the edge proxy |
| k8s VNET | 10.0.1.0/24 | Proxmox bridge `vmbr1`. The router has no route to it, so nothing reaches it from the LAN except through the bastion |

## Hosts

| Host | Address | Role |
|---|---|---|
| Home router | 192.168.1.1 | dst-nat :443 → edge proxy |
| Edge proxy (NPM) | 192.168.1.253 | Routes by hostname to Caddy on the bastion |
| Bastion | 192.168.1.40 + 10.0.1.40 | SSH jump host; Caddy bridges HTTP to the ingress VIP (`ip_forward=0`) |
| Proxmox VE | 192.168.1.237 / 10.0.1.1 | Runs every VM; gateway of the VNET, masquerades its outbound traffic to the LAN |
| ingress-nginx | 10.0.1.88 (MetalLB VIP) | Cluster ingress; the VIP is announced over L2 by the workers |
| Control plane ×3 | 10.0.1.20–.22 | Kubernetes control plane (Kubespray) |
| Workers ×3 | 10.0.1.30–.32 | Workloads, Calico CNI |
| Kubespray deployer | 10.0.1.10 | Runs the cluster install; not in the diagram |
| NAS | 192.168.1.254 | NFS for the `nfs-csi` volumes, HashiCorp Vault :8200, NUT server :3493 with the UPS on USB |

## Paths

- **Inbound (internet → pod):** Cloudflare → router :443 → edge proxy → Caddy on the
  bastion :80 → ingress-nginx VIP → Service → Pod. The bastion is the only way into the
  VNET. Detailed walkthrough: [expose-architecture.md](expose-architecture.md).
- **Outbound (cluster → LAN):** nodes use the Proxmox host (10.0.1.1) as their gateway and
  leave NATed as 192.168.1.237. That is how pods reach NFS volumes and Vault (through
  external-secrets) on the NAS. Because of the NAT, the NAS sees every cluster
  connection as coming from 192.168.1.237. An allow list on the NAS therefore needs only
  that address, not the node IPs.
- **Power:** the Proxmox host polls the NUT server on the NAS (:3493) to learn when the
  UPS is on battery.
- **Admin:** SSH to any node goes through the bastion (`ProxyJump`); see
  [architecture.md](architecture.md#admin-access).
