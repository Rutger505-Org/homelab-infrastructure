# homelab-infrastructure

Three Proxmox nodes running Debian VMs (rocky: Arch) and LXC containers, all as code. This README only covers what the code can't tell you; for everything else read the files below.

## Where things live

- `ansible/inventory.yml`: every VM and container (address, id, node, size) and the LAN/IPv6 address plan. Source of truth for OpenTofu and Ansible.
- `proxmox/` (OpenTofu): creates the VMs from cloud images and the containers from the Debian template. cloud-init only sets the login user, SSH keys and guest agent; a container only gets root's SSH keys.
- `ansible/playbook.yml`, `ansible/roles/<role>/`: configures each guest. Versions and settings in the role's `defaults/`.
- `ansible/proxmox.yml`, `ansible/proxmox-inventory.yml`: the Proxmox nodes themselves (key-only SSH, mail, automatic Debian updates, kernel reboots, no-nag patch, tag colors, timezone), over root SSH. Separate inventory so OpenTofu never sees the nodes.
- `dns/` (OpenTofu): every Cloudflare record of `rutgerpronk.com` and `rutgerpronk.nl`. Dashboard edits are drift and get reverted.
- `internal-dns/` (OpenTofu): on both AdGuard instances (`adguard-1`, `adguard-2`), AdGuard rewrites (`homelab.rutgerpronk.com` and `*.homelab.rutgerpronk.com` → reverse proxy), the blocklist against DoH bypass (HaGeZi Encrypted DNS Bypass), and all custom filtering rules (allowlist). Rewrites and lists added in the web UI are left alone; custom rules added there get reverted.
- `tailscale/` (OpenTofu): the tailnet policy file (`policy.hujson`: grants, SSH, tag owners, route auto-approval, tests) and split DNS for `homelab.rutgerpronk.com` → both AdGuard instances. Admin console edits are drift and get reverted.
- `.github/workflows/`: `deploy.yaml`, `dns.yaml`, `internal-dns.yaml`, `tailscale.yaml`, and the secrets/vars they need. `.github/deploy-services.yaml` maps changed paths to services.

OpenTofu state is in the R2 bucket `homelab-tofu-state` (one key per root), encrypted with `TOFU_STATE_PASSPHRASE` (Bitwarden). Not in k3s, so it survives the cluster.

## CI

- PR: `tofu plan` and `ansible-playbook --check --diff` against the live VMs (VMs the PR adds are skipped). Push to main: apply. A manual run deploys every service, e.g. to undo manual changes.
- One Ansible job per service, limited to its inventory group. A `shared` path deploys all services.
- Check mode skips commands, so read-only probes need `check_mode: false`, otherwise later tasks report fake changes.
- CI joins the tailnet as `tag:ci-homelab` and reaches the LAN through the `tailscale` or `tailscale-2` subnet router (one per node, same route; Tailscale fails over between them). Both down: run locally.
- `internal-dns` also applies after every successful deploy, so a rebuilt AdGuard container gets its rewrites back.

## Common changes

- Add a VM: host in the inventory (all size fields required, no defaults; `memory_min` is the balloon floor, see the inventory header), a play in `playbook.yml`, the group in `deploy-services.yaml`. Optional `os: arch`, `ansible_user`. For real memory metrics in Grafana: role `node_exporter` in its play, `ansible/roles/node_exporter/**` in its `deploy-services.yaml` entry, port 9100 open to the k3s nodes in its firewall, and its address in scrape job `node-vms` in kubernetes-infrastructure's `7-monitoring/main.tf`.
- VM or container: LAN-only services are unprivileged LXC containers (`guest_type: lxc`, see the inventory header), anything reachable from the internet stays a VM. Containers log in as root without sudo, so a role must not rely on `become` switching users. Docker needs `lxc_keyctl: true`, a TUN device `lxc_devices: [/dev/net/tun]`.
- Both are root@pam only in Proxmox, which an API token never is: OpenTofu mints a root@pam ticket over its root SSH login for calls under `/nodes/` (`root_ticket` in `proxmox/providers.tf`).
- Move a VM to a container: `guest_type: lxc` and a new `vm_id` on the host. Stop the old VM first if the container takes over its address, and copy data over by hand (tar over SSH, then rerun the deploy).
- Move a VM or container to another node: `proxmox_node` in the inventory, plus the memory sums in its header. A container is down while its disks are copied; one with `lxc_devices` is untested.
- Rebuild a VM or container: `prevent_destroy` in `proxmox/modules/{vm,lxc}/main.tf` fails the run; remove it on purpose.
- Changing `ansible_host`: new cloud-init instance id, so new address and new SSH host keys on next boot.
- SSH keys: `ssh_authorized_keys` in the inventory is the exact `authorized_keys` on every VM; keep `homelab-ci`. Per host extras: `ssh_extra_authorized_keys`.
- New `<service>.homelab.rutgerpronk.com`: an entry in `caddy_routes`, no DNS change; it also shows up on the `homelab.rutgerpronk.com` landing page. Some apps must trust the proxy (`192.168.178.207`, and the k3s nodes for the one in kubernetes-infrastructure `11-reverse-proxy` that replaces it):
  - Home Assistant: done by the role, in the confirmed (`stable`) slot of `.storage/http` (YAML `http:` is ignored since 2026.8); from the `reverse_proxy` and `k3s_server` groups
- Upgrade a service: bump its `*_version` in the role defaults.
- Use homelab names from a device: Tailscale with DNS and routes accepted (`tailscale up --accept-dns --accept-routes`).
- Guest DNS: every guest resolves through `adguard-1` + `adguard-2` (`local.nameservers` in `proxmox/main.tf`), AdGuard itself through the modem. A guest that resolves through the modem gets the public IP for `*.homelab.rutgerpronk.com`; check `resolvectl status`. `rocky` also runs `workstation`'s home-dns step, which ignores the DNS servers the modem announces over IPv6. Guests have static addresses, so this is the only place their DNS comes from. Pods (`k3s_nameservers`) still use the modem. Cloud-init applies a changed DNS server on the VM's next boot.

## Manual and not automated

- **No backups** (no vzdump/PBS), except PostgreSQL. k3s PVCs live on the root disk and are lost on rebuild.
- PostgreSQL (`postgres`, klaas): only the fallback from before the apps moved to the cluster in kubernetes-infrastructure `10-postgres` (2026-12-30). Going back to it loses everything written since. Every night at 04:00 and on every deploy of it the roles and each database are dumped to the SeaweedFS bucket `postgres-backups` (prodesk), kept 30 days: at worst a day of changes is lost, and everything when both nodes are. By hand: `systemctl start postgres-backup`, log in `journalctl -u postgres-backup`. Restore into a new database, check it, then swap names; needs the SeaweedFS admin key, the container's own key can only write:
  ```bash
  weed shell <<< 'fs.ls /buckets/postgres-backups/databases/<app>'   # on seaweedfs: pick a dump
  # on postgres
  curl -f --aws-sigv4 aws:amz:us-east-1:s3 -u "$SEAWEEDFS_ADMIN_ACCESS_KEY:$SEAWEEDFS_ADMIN_SECRET_KEY" \
    -o /tmp/app.dump http://192.168.178.214:8333/postgres-backups/databases/<app>/<time>.dump
  chmod 644 /tmp/app.dump
  runuser -u postgres -- createdb -O <app> <app>-restored
  runuser -u postgres -- pg_restore --exit-on-error -d <app>-restored /tmp/app.dump
  ```
- Minecraft test server (`minecraft-test`, klaas): `192.168.178.209`, whitelist only, no backups. Every minute it looks for a new version of two archives in the SeaweedFS bucket `minecraft-test` and restarts with them; nothing runs until there is a world. `server.tar.gz` goes over the server directory (`plugins/`, `whitelist.json`, `ops.json`), `world.tar.gz` replaces the world and keeps the previous one as `world.old`. `latest.log` in the bucket is the server's log. The key is `SEAWEEDFS_MINECRAFT_TEST_*`, also on rocky in `~/.config/minecraft-test/curlrc`:
  ```bash
  curl -f -K ~/.config/minecraft-test/curlrc -T server.tar.gz http://192.168.178.214:8333/minecraft-test/server.tar.gz
  ```
- A container that took over a VM's address has new SSH host keys: `ssh-keygen -R <address>` locally.
- cloud-init only runs on first boot; changes reach new VMs only (SSH keys excepted).
- AdGuard Home: two instances, `adguard-1` (prodesk) and `adguard-2` (lade): DNS for the guests (`local.nameservers`) and for the PC and laptop, which `Rutger505/workstation` points at both while they are home; no network-wide blocking. The rest of the LAN gets DHCP and DNS from the modem, which knows nothing of AdGuard: those devices resolve `*.homelab.rutgerpronk.com` to the public IP. A public DNS record with the LAN address is no way around that, the modem drops DNS answers with a private address. The config is seeded once, then owned by each web UI. Web UI settings are not synced between them: change both, or put it in `internal-dns/`. Changing the password secret does not change a running instance.
- Ziggo modem after a reset: port forwarding 80 and 443 (TCP+UDP, UDP for HTTP/3) → Traefik `192.168.178.230`, needed for every public `*.rutgerpronk.com`/`rutgerpronk.nl` site; DHCP on, no DNS servers of our own (IPv4 and IPv6): never point them at AdGuard, that makes it network-wide again. Over IPv6 the modem announces Cloudflare and Google as DNS servers.
- Home Assistant: onboarding creates the owner; add the MQTT integration with broker `localhost`. Proxy trust in the UI (HTTP server) gets overwritten by the role; other HTTP server settings stay. The role fails on an unknown `.storage/http` version after an HA upgrade: check the format, bump the expected version.
- rocky VM (agent VM: Claude Code and Codex in T3 Code threads; login user `zeroclaw`): T3 Code runs as the user unit `t3code`, only reachable through Caddy (`t3-code.homelab`). The role installs `rocky_t3_code_version` and never downgrades: update with `t3 update` on the VM, or bump the version here (either restarts it and ends its running agents). A deploy only installs missing packages, it never upgrades or reboots: the weekly `vm-health-check` (Mon 04:00, Rutger505/agents `scheduled/`) does both. Adding a package can therefore fail with a 404 when the mirror already dropped the version in the VM's package database: run that upgrade first, then redeploy. By hand after a rebuild: `claude` and `codex` login, `t3 pair` per device, projects and settings; `~/.t3/userdata` (threads, settings, sessions) is not backed up and lost on a rebuild. Dotfiles come from `Rutger505/workstation` (headless: the role stows it and runs a few install steps, never its desktop `install.sh`). Instructions, skills and user timers come from `Rutger505/agents` in `~/.agents`: the role clones it once and runs its idempotent `bin/install`; its agents-sync timer keeps it on `origin/main`. `rocky_workstation_stow_ignore` keeps workstation's stow off `~/.claude/CLAUDE.md`, which `bin/install` links to `~/.agents/AGENTS.md`. A bigger `disk_size` only grows the disk: grow the partition and filesystem by hand or reboot (cloud-init growpart). `/tmp` is on disk, not tmpfs (`tmp.mount` masked), and emptied on every boot by tmpfiles; a change to that needs a reboot.
- rocky-temp VM (klaas, `192.168.178.219`, `t3-code-temp.homelab`): temporary second agent VM, same role as rocky, for when proxmox-lade is off. Shares no threads with rocky, and has no WhatsApp, scheduled tasks or other logins until someone sets them up; keep it that way, else both VMs do the same work. Once by hand, over `ssh zeroclaw@192.168.178.219`: `claude` and `codex` login (log in again, never copy rocky's credentials: a refresh on one VM can log out the other), `gh auth login`, `t3 pair` per device. Remove: push its work, delete VM 915 in Proxmox, then drop it from the inventory and `caddy_routes` in a PR (`prevent_destroy` blocks the other order).
- Grafana is LAN only: Caddy is its only route in, to its MetalLB address `.231`.
- Finance is LAN only the same way, on `.234`. It has no authentication, so it must never get an ingress or a public route.
- New Proxmox node: static address, ext4 (OpenTofu expects `local-lvm`), no guests, same version as the others; join it in the UI (Datacenter → Cluster) before merging it into `proxmox-inventory.yml`, else CI can't log in.
- Proxmox SSH keys: `ssh_authorized_keys` are only added on the nodes, never removed (the file also holds the cluster's own keys). Revoke a key by hand in `/etc/pve/priv/authorized_keys`.
- Proxmox mail goes to the e-mail address of `root@pam` (Datacenter → Permissions → Users), sent through the SMTP login in `PROXMOX_SMTP_SASL_PASSWD` (`[host]:port user:password`). Automatic updates cover Debian packages only; upgrade Proxmox itself (`pve-*`, kernel) per node in the UI. A node with a newer kernel installed reboots on its own night (`proxmox_reboot_calendar`), only when all nodes, both AdGuards, both Tailscale routers and every k3s server are up; otherwise it mails why and tries again a week later.
- Proxmox no-nag: the run fails when a widget toolkit update breaks the patch. Tag style changes made in the UI get overwritten.

### k3s CA bundle

`K3S_CA_BUNDLE` holds the cluster CAs (including private keys: full cluster admin), so a rebuilt cluster keeps working with existing kubeconfigs. The role refuses to install without it. Export it from the running server (pack first, so a sudo prompt can't end up in the secret):

```bash
ssh -t debian@192.168.178.201 'sudo sh -c "cd /var/lib/rancher/k3s/server/tls && tar -czf ~debian/k3s-ca.tar.gz *-ca.crt *-ca.key service*.key \$(ls -d etcd/*-ca.* 2>/dev/null) && chown debian ~debian/k3s-ca.tar.gz"'
ssh debian@192.168.178.201 'tar -tzf k3s-ca.tar.gz'   # expect server-ca.key, client-ca.key, ...
ssh debian@192.168.178.201 'base64 -w0 k3s-ca.tar.gz && rm k3s-ca.tar.gz' \
  | gh secret set K3S_CA_BUNDLE -R Rutger505-Org/homelab-infrastructure
```

## One-time setup

- Proxmox API token, on one node:
  ```bash
  pveum user add terraform@pve --comment "OpenTofu"
  pveum acl modify / --users terraform@pve --roles Administrator
  pveum user token add terraform@pve opentofu --privsep 0   # secret: PROXMOX_VE_API_TOKEN=terraform@pve!opentofu=<secret>
  ```
- Enable `Snippets` and `Import` content on the `local` storage.
- `ssh-keygen -t ed25519 -f homelab-ci -C homelab-ci`; public key in `/root/.ssh/authorized_keys` on every node (shared by the cluster, so a node that joins gets it) (OpenTofu uploads snippets over SSH), private key as `HOMELAB_SSH_PRIVATE_KEY`.
- R2 bucket `homelab-tofu-state` with an Object Read & Write token; state passphrase of 16+ characters.
- Tailscale OAuth clients: CI (`auth_keys` write, `tag:ci-homelab`), router (`auth_keys` write, `tag:homelab`, never expires so a rebuild can rejoin), admin (`policy_file` and `dns` write) → `TAILSCALE_ADMIN_OAUTH_CLIENT_ID`, `TAILSCALE_ADMIN_OAUTH_CLIENT_SECRET`, for `tailscale/`. Tags and access rules are in `tailscale/policy.hujson`.
- Cloudflare token with `Zone:DNS:Edit`, `Zone:Single Redirect:Edit`, `Zone:Zone:Read` on both zones → `CLOUDFLARE_DNS_API_TOKEN`, for `dns/`.
- Cloudflare token with only `Zone:DNS:Edit` on `rutgerpronk.com` → `CADDY_CLOUDFLARE_API_TOKEN`, for the reverse proxy's DNS-01 challenge.
- Secrets with a non-obvious value: `K3S_TOKEN` (`openssl rand -hex 32`), `SEAWEEDFS_DASHBOARD_PASSWORD` (`openssl rand -base64 24`, login `admin` on seaweedfs.homelab), `ADGUARD_ADMIN_PASSWORD_HASH` (`htpasswd -nbBC 10 "" <password> | tr -d ':\n'`, plain text in `ADGUARD_ADMIN_PASSWORD`), `OPENCLAW_READONLY_KUBECONFIG` (kubernetes-infrastructure `4-rbac`), `ZEROCLAW_SSH_PRIVATE_KEY` (GitHub key `zeroclaw-vm-managed`).

## Running locally

When CI can't reach the LAN. From the LAN, with your SSH key in the agent and on the Proxmox nodes: export the `env:` blocks of `deploy.yaml` (R2 keys as `AWS_*`, `TF_VAR_state_passphrase`, `PROXMOX_VE_*`, the service secrets under the same names), then:

```bash
tofu -chdir=proxmox init && tofu -chdir=proxmox apply
cd ansible && ansible-playbook playbook.yml   # nodes: ansible-playbook -i proxmox-inventory.yml proxmox.yml
```
