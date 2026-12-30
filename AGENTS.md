# homelab-infrastructure

Proxmox VMs/LXCs (OpenTofu), guest config (Ansible), Cloudflare DNS, AdGuard rewrites, tailnet policy. This file = where, how and what can break; README.md = CI details, manual steps, secrets, running locally.

## Commands

```bash
actionlint
tofu fmt -check -recursive
cd ansible && ansible-playbook playbook.yml --syntax-check
cd ansible && ansible-lint -q roles/<role>     # main already has findings: only fix what you add
cd <root> && TF_VAR_state_passphrase=dummy-passphrase-16 tofu init -backend=false -input=false >/dev/null && tofu validate -no-color
```

- No tests locally. The PR's `tofu plan` and `ansible-playbook --check --diff` are the real check: read both.

## Map

- `ansible/inventory.yml`: **source of truth for guests**, read by tofu (`proxmox/`) and Ansible. `guest_type: lxc` = container, else VM; sizes, node, IP, boot order. Its header explains every field and the memory budget per node.
- `ansible/playbook.yml`: one play per inventory group → roles. `ansible/proxmox.yml` + `proxmox-inventory.yml`: the Proxmox nodes themselves.
- `ansible/roles/`:
  - `adguard` (DNS server), `caddy` (LAN reverse proxy; `caddy_routes`, `caddy_redirects`), `home_assistant`, `tailscale_router`.
  - `k3s` (`k3s_version`, `k3s_traefik_ip`, `k3s_api_vip`, Traefik config), `seaweedfs` (`seaweedfs_buckets`, `seaweedfs_private_buckets`, identities in `templates/s3.json.j2`).
  - `postgres` (fallback, no longer used by the apps; `postgres_databases`: one database + role per app; nightly dumps to the SeaweedFS bucket `postgres-backups`).
  - `minecraft_test`: Paper server to try out plugins, LAN only; plugin and world come from the private SeaweedFS bucket `minecraft-test`.
  - `rocky`: agent VM (`rocky_packages`, `rocky_aur_packages`, units, timers, secrets).
  - Shared: `ssh_keys`, `journald`, `swap`, `node_exporter`. Nodes: `proxmox_ssh` (key-only SSH, adds the inventory's keys), `proxmox_mail` (Postfix relay, secret `PROXMOX_SMTP_SASL_PASSWD`), `proxmox_updates` (unattended-upgrades, Debian packages only), `proxmox_reboot` (weekly reboot into a newer kernel, `proxmox_reboot_calendar` per node), `proxmox_no_nag`, `proxmox_tag_colors`.
- `proxmox/`: `main.tf` (images, `module.vm`/`module.lxc` over the inventory, `local.nameservers`, `moved` blocks), `modules/vm`, `modules/lxc`.
- `dns/`: Cloudflare, one file per zone (`rutgerpronk-com.tf`, `rutgerpronk-nl.tf`).
- `internal-dns/`: `modules/adguard` (wildcard rewrite, blocklist, custom rules) applied to both AdGuards from `main.tf`.
- `tailscale/`: `policy.hujson` (ACL with its own tests), split DNS in `main.tf`.
- `.github/workflows/`: `deploy.yaml` (guests), `dns.yaml`, `internal-dns.yaml`, `tailscale.yaml`. `.github/deploy-services.yaml`: paths → services to deploy.

## Data flow

- Guests: `deploy.yaml` → changed services from `deploy-services.yaml` → tofu in `proxmox/` → Ansible per changed service (matrix). Anything under `shared` there (inventory, playbook, `proxmox/**`) deploys every VM service.
- Secret: GitHub secret → `env` in `deploy.yaml` → role default via `lookup('ansible.builtin.env', …)` → template.
- LAN name: wildcard rewrite in AdGuard → `reverse-proxy` → route in `caddy_routes` → service.
- After each homelab deploy on main `internal-dns.yaml` runs again, so a rebuilt AdGuard gets its rewrites back.

## Recipes

- **LAN service behind a name**: `caddy_routes` (`roles/caddy/defaults/main.yml`). No DNS change: `*.homelab.rutgerpronk.com` already points at the proxy.
- **Add a guest**: host in the inventory (all size fields), play in `playbook.yml`, group in `deploy-services.yaml`; check the memory sums in the inventory header. README "Common changes".
- **Resize a guest**: inventory; assume it reboots (Blast radius). Disks only grow.
- **Bucket/key on SeaweedFS**: `roles/seaweedfs/defaults` + identity in `s3.json.j2` + secret as above.
- **Database for an app**: not here but on the PostgreSQL cluster in k3s, kubernetes-infrastructure `10-postgres`. The `postgres` container only keeps the data from before that move (2026-12-30) as a fallback: nothing writes to it.
- **Package/tool on the agent VM**: `rocky_packages`/`rocky_aur_packages`, only for VM wiring; agent instructions, skills and shell timers live in Rutger505/agents.
- **New secret**: `gh secret set` → `env` in `deploy.yaml` → role default → add an assert/check when empty must fail.
- **Version bump** (k3s, AdGuard Home, …): variable in the role's `defaults/main.yml`; k3s: read the blast radius first.
- **Public DNS record**: `dns/<zone>.tf`. **Tailnet access**: `policy.hujson` + a test in the same file.
- **SSH key**: `ssh_authorized_keys` in the inventory; unlisted keys are removed on deploy (Proxmox nodes: only added, revoke by hand), keep `homelab-ci`.
- **Rename a guest/module**: `moved` block in the same PR, else tofu wants to replace the guest.
- **VM metrics in Grafana**: role `node_exporter` in the play + its path in `deploy-services.yaml` + firewall for the k3s nodes, then the target in job `node-vms` in kubernetes-infrastructure `7-monitoring/main.tf`.

## Rules

- Branch from `origin/main`, PR, squash-merge. Merge = apply (path filters per workflow).
- **Every PR says which guests restart.**
- Guest DNS is static from tofu (`local.nameservers` in `proxmox/main.tf`): guests → both AdGuards, AdGuard → modem. **Never add the modem as fallback** (resolved switches to it, `*.homelab` then resolves to the public IP). The modem also announces public DNS servers over IPv6: role `router_dns` ignores those on every guest.
- No host named like its group: `--limit` then picks only that host.
- Roles, roots or guests added/moved: update Map/Recipes here in the same PR.

## Network SPOFs

- Guest DNS (and PC/laptop, set on the machines) = `adguard-1` (prodesk) + `adguard-2` (lade). Both down = guests can't resolve. Modem does LAN DHCP + DNS for everything else.
- CI + remote access reach the LAN only via subnet routers `tailscale` (lade) + `tailscale-2` (prodesk). Both down = run locally (README).
- One Proxmox node down = one of each pair gone. Never take down both nodes, or both of a pair, at once.

## Blast radius of an apply

- tofu applies in parallel: a change in `proxmox/modules/vm` or `modules/lxc` hits **every guest of that type at once**.
- `initialization` change (DNS, IP, …) reboots: VMs (cloud-init rebuild + bpg `reboot_after_update`), LXCs always. The plan doesn't show reboots; check the bpg update code.
- VM hardware change (`serial_device`, cpu, …): bpg reboots via the Proxmox reboot API (shutdown + start).
- **Never reboot a tailscale router in the same apply as other guests**: CI's connection resets mid-apply (https://github.com/Rutger505-Org/homelab-infrastructure/pull/116).
- Failed apply after the config PUT: state already has the new values, rerun says "No changes", but the cloud-init rebuild/reboot never happened. Fix: Proxmox UI Reboot of those VMs (full stop/start regenerates cloud-init; reboot inside the guest doesn't).
- k3s servers run embedded etcd: it needs a majority of them up, so never restart two at once (the play has `serial: 1`). The first host in `k3s_server` starts the cluster, the rest join it; a rebuilt server must not be first (the role refuses).
- Never run `k3s-uninstall.sh`/`k3s-agent-uninstall.sh` on a node: they delete its local-path volumes.
- Kubernetes API: `192.168.178.204` (`k3s_api_vip`), a floating address keepalived keeps on a k3s server whose API is ready. Kubeconfigs use it, never one server's own address.
- One k3s server down: noticed after 20 s, its pods start elsewhere 20 s later (`config.yaml.j2`, `kubelet.yaml.j2`); pods with a local-path volume on that node are down until it is back. Planned: `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data` first, `kubectl uncordon <node>` after, then apps move before it goes off. Two down = no Kubernetes API.
- Change restarting both of a pair (adguard, tailscale, k3s): split per node over two PRs/applies, or let Rutger pick the moment.
