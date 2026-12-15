# OpenStack Ops Toolkit

A modular command-line toolkit for OpenStack administration, operations, and troubleshooting.

All operational tasks are plain Bash scripts. Each script describes itself with a small
**metadata header** (`@name`, `@description`, `@mutates`, …), and the toolkit discovers them
automatically — no registration needed. A **k9s-style terminal UI** lets you search, preview,
and run those scripts with OpenStack credentials already loaded.

```
╭────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╮
│ 🔎 scripts>   < 5/5 ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────  │
│   Context:  admin-openrc.sh               <enter>   Run       <alt-p>   Preview          ___   ___  _____                                          │
│   Cloud:    keystone.example.com:5000     <ctrl-e>  Source    <ctrl-d>  Preview down    / _ \ / _ \|_   _|                                         │
│   Region:   RegionOne                     <ctrl-r>  Reload    <ctrl-u>  Preview up     | (_) | (_) | | |                                           │
│   User:     admin                         <ctrl-o>  Context   <esc>     Clear filter    \___/ \___/  |_|                                           │
│   Project:  admin                         <?>       Help      <ctrl-c>  Quit                                                                       │
│   ──── Scripts(all)[5] ────                                                                                                                        │
│   NAME                       CATEGORY  MUTATES  DESCRIPTION                                                   TAGS                                 │
│ ▌ Assign User to Project     identity  yes      Assign the member or admin role to a user on a project        keystone, role, user, project        │
│   Floating IP Information    network   no       Look up a floating IP (or a list from a file, saved as CSV…   neutron, floating-ip, port, serve··  │
│   Instances Information      servers   no       Show instance name, project, and domain for an instance ID…   nova, server, instance, project, ··  │
│   Live Migrate Instances     servers   yes      Live migrate a list of instances to a target compute host w…  nova, live-migration, rebalance, ··  │
│   Import Volume from NetApp  volumes   yes      Bring an existing NetApp volume under Cinder management (ci…  cinder, volume, netapp, manage, i··  │
│ ╭────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╮ │
│ │ Assign User to Project                                                                                                                   1/126 │ │
│ │ ────────────────────────────────────────                                                                                                       │ │
│ │ Category : identity                                                                                                                            │ │
│ │ Path     : /opt/openstack-ops-toolkit/identity/assign-user-to-project.sh                                                                       │ │
│ │ Mutates  : ⚠️  yes — mengubah resource (konfirmasi sebelum dijalankan)                                                                         │ │
│ │ Requires : admin                                                                                                                               │ │
│ │ Tags     : keystone, role, user, project                                                                                                       │ │
│ ╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯ │
╰────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯
```

## Features

- **Auto-discovery** — scripts are found by scanning the category directories and reading the
  metadata header of each script. The script file is the single source of truth.
- **k9s-style layout** — info panel (context, cloud, region, user, project), key hints, a titled
  script table (`NAME`, `CATEGORY`, `MUTATES`, `DESCRIPTION`, `TAGS`), and a preview pane.
- **Fuzzy search** — type to search scripts by name, category, description, or tags
  (powered by [fzf](https://github.com/junegunn/fzf)).
- **Safety marker** — scripts with `@mutates: yes` are highlighted, and the launcher asks for
  confirmation before running them (in addition to the script's own confirmation).
- **Preview pane** — category, path, mutates, requires, tags, description, and
  syntax-highlighted source of the selected script.
- **Credentials loaded once** — pick an OpenStack RC file at start; every script inherits the
  `OS_*` variables. Switch RC file anytime with `Ctrl-O`.
- **Stay in the TUI** — after a script finishes you return to the list; the result (success,
  exit code, or cancelled) is shown in the title bar.
- **Optional local override** — `scripts.env` can rename, hide, or add scripts per server.
- **`--list`** — print all scripts as a Markdown table (for documentation and CI).
- **Graceful fallback** — without fzf, a plain numbered menu with text filtering is used.
- **Audit logging** — every run is logged (who, which script, which resource, which OpenStack
  context, result) per category under `log/`, with a `run_id` to trace one execution. Secrets are
  never logged. See [Logging](#logging).

## Requirements

| Requirement | Notes |
|---|---|
| Bash ≥ 4 | |
| [python-openstackclient](https://docs.openstack.org/python-openstackclient/) | `openstack` CLI, used by the scripts and to verify credentials |
| [fzf](https://github.com/junegunn/fzf) ≥ 0.20.0 | Terminal UI |
| [jq](https://jqlang.org/) | JSON parsing of OpenStack CLI output (e.g. *Live Migrate Instances*) |
| Core utilities | `awk`, `sed`, `grep`, `find`, `sort`, `head`, `wc`, `basename`, `dirname`, `realpath`, `install`, `date`, `mktemp`, `stat`, `df`, `sha256sum`/`sha512sum`/`md5sum` (coreutils), `flock` (util-linux) |
| `sudo` | Only for installation, when not running as root |

Optional:

| Optional | Used for |
|---|---|
| python-cinderclient (`cinder`) | *Import Volume from NetApp* script |
| `qemu-img` (qemu-img / qemu-utils) | *Upload Image*: virtual size (default `--min-disk`) and optional conversion to raw. Without it both are skipped |
| `ansible-inventory`, `ssh`, `scp`, `ssh-keygen` | *Collect sosreport* (RHOSP undercloud only; present on a director/undercloud node) |
| `curl` | *Collect Public Floating IPs*, *List Instances by Host*, and *IP Information*: `--method api` (one API request per page, through `lib/api.sh`). Without it `auto` falls back to `cli` |
| [bat](https://github.com/sharkdp/bat) | Syntax highlighting in the preview pane |
| `less` (or `$PAGER`) | Full source viewer (`Ctrl-E`) and help |

Example on RHEL / Rocky / Fedora:

```bash
sudo dnf install -y python3-openstackclient fzf jq bat
```

Example on Ubuntu / Debian:

```bash
sudo apt-get install -y python3-openstackclient fzf jq bat
```

> What each script can do depends on the role of the OpenStack credentials you load.
> The `@requires` metadata (shown in the preview pane) tells you what a script needs.

## Installation

```bash
git clone https://github.com/walsptr/openstack-ops-toolkit.git
cd openstack-ops-toolkit
./install.sh        # or: bash install.sh

# Recommended when several non-root operators share the toolkit:
sudo groupadd osops && sudo usermod -aG osops <user>   # once; users re-login afterwards
./install.sh --log-group osops
```

The installer:

1. Checks all requirements **before** escalating to root (so an `openstack` client installed in
   your user `PATH` or a virtualenv is detected) and prints install hints for anything missing.
2. Re-runs itself with `sudo` if needed.
3. Discovers the scripts (same parser as the TUI) and copies every category directory that
   contains a script with `@name` — plus `lib/` if present — to `/opt/openstack-ops-toolkit/`.
   If the repository is already located there, copying is skipped.
4. Never creates or modifies `scripts.env`. If an existing `scripts.env` contains entries that are
   now redundant (same path and same name as discovered), it prints them so you can remove them.
5. Creates `log/` and one `log/<category>/` per discovered category, owned by the log group with
   mode `2775` (setgid, so new files inherit the group). Existing log files are never deleted or
   overwritten; only their group and group-write bit are adjusted.
6. Installs the command to `/usr/local/bin/openstack-ops-toolkit`.

Installer options:

| Option | Description |
|---|---|
| `--log-group GROUP` | Group that owns `log/` (must exist). Members can write logs. Default: the primary group of the user running `sudo` (`SUDO_USER`) |
| `--skip-checks` | Skip the requirement check (not recommended) |
| `-y`, `--yes` | Deprecated, has no effect (kept for compatibility) |
| `-h`, `--help` | Show help |

To update, pull the latest changes and run `./install.sh` again.

## Usage

```bash
openstack-ops-toolkit
```

On start you pick an OpenStack RC file, or type a path. Candidates are searched up to 3 levels
deep in your home directory and the workdir, shallowest first:

- names matching `*openrc*`, `*rc.sh`, or `*-rc`;
- any other file ending in `rc` (e.g. `stackrc`, `overcloudrc`, `adminrc`) that contains
  `export OS_AUTH_URL=` or `export OS_CLOUD=`. Hidden files such as `.bashrc` and files over
  64 KiB are skipped.

An RC file that only sets `OS_CLOUD` (the RHOSP 17.1 `stackrc`; credentials come from
`clouds.yaml`) is shown as `Cloud: clouds.yaml: <name>`. Lines containing
`PASSWORD`, `SECRET`, or `TOKEN` are hidden in the picker preview. The credentials are verified
with `openstack token issue` before the TUI opens.

```bash
# Skip the RC prompt
openstack-ops-toolkit --rc ~/admin-openrc.sh

# Use a custom working directory (scripts are discovered there)
openstack-ops-toolkit --workdir /path/to/workdir

# Plain numbered menu, no TUI
openstack-ops-toolkit --no-fzf

# Print the script list as a Markdown table (no RC file needed)
openstack-ops-toolkit --list
```

| Option | Description |
|---|---|
| `--workdir PATH` | Directory to discover scripts in (default `/opt/openstack-ops-toolkit`); `scripts.env` there is optional |
| `--rc FILE` | OpenStack RC file to load (skips the prompt) |
| `--no-fzf` | Use the plain numbered menu |
| `--list` | Print scripts (name, category, path, mutates, description) as a Markdown table and exit |
| `-h`, `--help` | Show help |

You can also run it directly from the repository with `bash main.sh --workdir .`.

### Keyboard shortcuts

Press `?` inside the TUI for the full list.

| Key | Action |
|---|---|
| *type* | Search scripts — name, category, description, tags (fuzzy; prefix with `'` for an exact match) |
| `↑` / `↓` | Move selection |
| `Enter` | Run the selected script (asks for confirmation first if `MUTATES` is `yes`; a script marked `(<platform> only)` is not run, see `@platform`) |
| `Ctrl-E` | View the full script source in the pager |
| `Ctrl-R` | Re-discover scripts (and re-read `scripts.env`) |
| `Ctrl-O` | Switch OpenStack RC file (context) |
| `Alt-P` | Show / hide the preview pane |
| `Ctrl-D` / `Ctrl-U` | Scroll the preview pane |
| `Esc` | Clear the search filter |
| `?` | Help |
| `Ctrl-C` | Quit (while a script runs: stop that script and return to the TUI) |

## Operational scripts

Generated with `bash main.sh --workdir . --list`:

| Name | Category | Path | Mutates | Description |
|---|---|---|---|---|
| Assign User to Project | identity | `identity/assign-user-to-project.sh` | yes | Assign the member or admin role to a user on a project |
| Upload Image | images | `images/upload-img.sh` | yes | Upload an image to Glance with progress, sharing, and checksum verification |
| Collect Public Floating IPs | network | `network/collect-public-fip.sh` | no | Export floating IPs allocated from public networks to a CSV file |
| IP Information | network | `network/get-ip-info.sh` | no | Find who uses an IP: floating IPs and port fixed IPs (single IP or list) |
| List Routers | network | `network/list-routers.sh` | no | Daftar router beserta IP publik, network publik, project, dan domain → CSV di /tmp |
| Backup Network State | rhosp | `rhosp/backup-network-state.sh` | no | Backup ip route/rule, iptables, dan nftables dari node overcloud ke undercloud |
| Collect sosreport | rhosp | `rhosp/collect-sosreport.sh` | yes | Collect sosreport from selected RHOSP nodes (disables fencing safely when needed) |
| Restore Network State | rhosp | `rhosp/restore-network-state.sh` | yes | Restore iptables/nftables (dan route/rule terbatas) satu node dari backup, dengan dry-run dan auto-rollback |
| Search Container Logs | rhosp | `rhosp/search-container-logs.sh` | no | Search a keyword in OpenStack container logs across RHOSP nodes |
| View Container Logs | rhosp | `rhosp/view-container-logs.sh` | no | Search and read OpenStack container logs on RHOSP nodes (tail, follow) |
| Create VM | servers | `servers/create-vm.sh` | yes | Create an instance (boot from image or volume) with distro-aware cloud-init |
| Instances Information | servers | `servers/get-instance-info.sh` | no | Show instance name, project, and domain for an instance ID (or a list from a file, saved as CSV in /tmp) |
| List Instances by Host | servers | `servers/list-instances-by-host.sh` | no | Export instances on selected compute hosts to CSV (for maintenance notice) |
| Live Migrate Instances | servers | `servers/live-migrate.sh` | yes | Live migrate a list of instances to a target compute host with monitoring |
| Search Instance | servers | `servers/search-instance.sh` | no | Cari VM berdasarkan nama atau ID, tampilkan project, domain, fixed IP, dan floating IP |
| Delete Volume | volumes | `volumes/delete-volume.sh` | yes | Delete available Cinder volumes (single ID or list), including snapshots (--purge) |
| Import Volume from NetApp | volumes | `volumes/import-vol-from-netapp.sh` | yes | Bring an existing NetApp volume under Cinder management (cinder manage) |
| Migrate Volume | volumes | `volumes/migrate-volume.sh` | yes | Migrasi volume ke pool Cinder lain (batch), pool dipilih manual atau otomatis sesuai volume type |

### Live Migrate Instances (`servers/live-migrate.sh`)

Rebalance: moves a list of instances to one target compute host with live migration, one at
a time, with a confirmation per VM (or auto approve), progress monitoring, and abort. (Evacuating a compute host for maintenance is out of scope.) Requires an admin role, `jq`, and compute microversion ≥ 2.30.

```bash
# From the TUI: no arguments, everything is asked interactively.
bash servers/live-migrate.sh --file vms.txt --target compute-07 --dry-run   # plan only
bash servers/live-migrate.sh --file vms.txt --target compute-07 --interval 10 --timeout 45
bash servers/live-migrate.sh --file vms.txt --target compute-07 --no-confirm  # auto approve: no confirmation
```

| Option | Description |
|---|---|
| `--file PATH` | List of instance IDs, one per line. `#` comments, blank lines, CRLF, extra spaces and duplicates are handled; invalid UUIDs are recorded as `SKIPPED (invalid id)` |
| `--target HOST` | Target host (skips the picker; still validated as `nova-compute` enabled and up) |
| `--no-confirm` | Auto approve: every VM is migrated one at a time **without any confirmation** and without the pre-check; only VMs already on the target (or not found) are `SKIPPED`. The region is shown at the start |
| `--dry-run` | Pre-check all VMs and print the plan (`WILL MIGRATE` / `SKIP (<reason>)`); never migrates, no lock, no report file |
| `--interval SEC` | Polling interval (default 5) |
| `--timeout MIN` | Per-migration time limit before you are asked to wait or abort (default 30; `90s` for seconds). Never aborts automatically |
| `--delay SEC` | Pause between migrations (default 0) |
| `-h`, `--help` | Show help |

Flow:

1. The target host is chosen once from enabled/up compute hosts (fzf picker, or a numbered menu
   without fzf, with vCPU/RAM usage when the cloud reports it).
2. Without `--no-confirm` or `--dry-run` you then choose the confirmation mode: `1` per VM (manual
   approve, default) or `2` auto approve (same as `--no-confirm`). This is how the TUI, which
   passes no arguments, offers both modes.
3. Right before each VM's confirmation a pre-check runs: not found, status not `ACTIVE`, a
   `task_state` in progress, locked, or already on the target → `SKIPPED`.
4. A summary (name, ID, project, flavor, source/target host, boot-from-volume or local disk) is
   shown. Answer `y` migrate, `n` skip (`DECLINED`), `c` change the target for this VM only, `q`
   stop the batch (remaining VMs are reported as not processed). Default is `n`; there is no
   "yes to all".
   Auto approve: no prompt and no pre-check (operator decision). Only a VM already on the target
   (or not found by `server show`) is `SKIPPED`; for any other VM the migrate request is sent, and
   when Nova rejects it (e.g. not `ACTIVE`, locked, busy) the VM is `FAILED` with the API message.
   Use `Ctrl-C` to stop the batch.
5. While migrating, one status line shows status, migration status, memory progress, and elapsed
   time. Press `a` to abort (asks for confirmation). Abort is not instant: monitoring continues
   until Nova finishes; if the VM already reached the target it is `SUCCESS` ("abort terlambat").
   A rejected abort (e.g. post-copy) is shown and monitoring continues. When `--timeout` is
   reached you choose `w` (wait another period) or `a` (abort, with confirmation).
6. Result: `SUCCESS` (on target), `FAILED` (status `ERROR`, or still on the source after Nova rolled
   back — the error from `server event show` is included), `ABORTED`. After `SUCCESS`, power state
   and port bindings are checked (warning only). The exit code is 1 when any VM `FAILED`.

Safety: only one run at a time (`flock` on `log/servers/live-migrate.lock`); a warning if not
running inside `tmux`/`screen` (an SSH disconnect stops monitoring, not the migration); `Ctrl-C`
during a migration says the migration continues in Nova, offers to abort it, writes a partial
summary, and returns to the TUI.

Report: besides the daily log, each run writes
`log/servers/live-migrate-<run_id>-results.tsv` (timestamp, server_id, name, src_host, dst_host,
result, duration_s, message), one line as soon as each VM is done.

Environment: `OSOPS_COMPUTE_API_VERSION` (default `2.65`; lowered to the cloud maximum with a
warning, refused below `2.30`) and `OSOPS_OS_CMD` (OpenStack CLI command, default `openstack`).

**Known limitation (RHOSO):** `OSOPS_OS_CMD="oc exec -n openstack openstackclient -- openstack"`
only changes how the CLI is invoked. The `OS_*` credentials loaded by the toolkit are **not**
passed into the pod; the pod must have its own credentials (`clouds.yaml` / environment). Not yet
tested against RHOSO.

### Create VM (`servers/create-vm.sh`)

Creates one or more instances. By default the VM boots from a new volume; booting from the image
is also possible. cloud-init is set up for the image's distribution. Modifies resources: **yes**
(keypair, volume, server, floating IP). It works with upstream OpenStack and with RHOSP 17.1
(python-openstackclient 5.5.2). CLI options and the compute microversion are detected at runtime,
never assumed. A terminal is required, and there is always one `y/N` confirmation.

```bash
# From the TUI: no arguments, everything is asked (pickers with search)
servers/create-vm.sh

# Directly
servers/create-vm.sh --project dev --name web --image RHEL-9.4 --flavor m1.small \
    --network private --security-group default --public-key ~/.ssh/id_ed25519.pub
servers/create-vm.sh --name test --image cirros-0.6.2 --flavor m1.tiny --boot image --no-key
servers/create-vm.sh --name app --count 3 --volume-size 40 --volume-type ssd --keep-volume --dry-run
servers/create-vm.sh --name db --host compute-3.example.com --floating-ip public
```

| Option | Description |
|---|---|
| `--project`, `--project-domain` | Target project (name or ID; add the domain when a name exists in several domains) |
| `--name`, `--count N` | Name; with `--count` > 1 the VMs are `<name>-1`, `<name>-2`, ... (default 1) |
| `--image`, `--distro D` | Image, and an override of the detected distribution (`rhel`, `centos`, `ubuntu`, `debian`, `cirros`) |
| `--flavor` | Flavor (RAM ≥ image `min_ram`; when booting from the image, disk ≥ `min_disk`) |
| `--boot volume\|image` | Default `volume` |
| `--volume-size GB`, `--volume-type T` | Root volume size and type (default: the Cinder default type) |
| `--delete-volume-on-terminate` / `--keep-volume` | Delete the root volume together with the VM (default: delete) |
| `--network`, `--security-group` | Repeatable. The order of `--network` is the NIC order. Without `--security-group`, the target project's `default` security group is used without a picker. The picker is only shown when the project has no `default` (or more than one) |
| `--key-name`, `--public-key PATH`, `--no-key` | Key selection (see below) |
| `--username`, `--no-password` | Override the distribution's default user; log in with the key only |
| `--host`, `--availability-zone` | Target compute (admin) and zone |
| `--floating-ip NET` | Allocate a floating IP from this external network and attach it once the VM is `ACTIVE` |
| `--timeout MIN` (15), `--dry-run` | Wait limit per VM/volume; dry-run runs every step up to the summary and creates nothing |

**Project and scope**
- The project from the RC file is shown (name, ID, domain), and you can pick another one from
  `project list --my-projects`. An admin can also list all projects, but still needs a role in
  the chosen project.
- The scope changes **only inside the script process**: `OS_PROJECT_ID` is set, and
  `OS_PROJECT_NAME`, `OS_TENANT_*`, and `OS_PROJECT_DOMAIN_*` are unset. Every CLI call also gets
  `--os-project-id`, because with `OS_CLOUD` (`clouds.yaml`, used by the RHOSP 17.1
  `overcloudrc`) environment variables can be ignored, while CLI options always win.
- The scope is verified with `token issue`. Without a role in the project this fails: the script
  says so, suggests `identity/assign-user-to-project.sh`, and returns to the RC project.

**Images**
- Only `active` images are listed, and only when the name or the `os_distro` property matches
  `rhel`, `redhat`, `red hat`, `centos`, `ubuntu`, `debian`, or `cirros` (case-insensitive).
- The distribution is detected from `os_distro` first, then from the name.
- Metadata (`os_distro`, `min_disk`, `min_ram`, sizes) is read in one paginated Glance API call
  (`lib/api.sh`). Without `curl` or API access, the script falls back to `image show` per image,
  in parallel.

**Default user per distribution**

| Distribution | User |
|---|---|
| debian | `debian` |
| ubuntu | `ubuntu` |
| rhel | `cloud-user` |
| centos | `cloud-user` (old CentOS 7 images use `centos`: pass `--username centos`) |
| cirros | no cloud-init; the summary shows the image's built-in login `cirros` / `gocubsgo` (older images: `cubswin:)`) |

**Password**
- Each VM gets its own random 20-character password (letters and digits without `0 O o 1 l I`),
  made with `openssl rand`.
- Only its SHA-512 crypt hash (`openssl passwd -6`, password passed on stdin) goes into
  cloud-init. The plain password is never in the user-data, logs, files, or process arguments.
- It is shown **once** in the final summary. Optionally it can be saved to
  `/tmp/vm-credentials-<time>.txt` (permission 600, default no).

**cloud-init**
- The `#cloud-config` keeps the image's `default` user and adds the chosen user with
  `sudo: ALL=(ALL) NOPASSWD:ALL`, `/bin/bash`, the password hash, the public key in
  `ssh_authorized_keys`, `ssh_pwauth`, and `chpasswd: {expire: false}`.
- The template is the function `render_cloud_init`.
- The user-data file is created with permission 600 in a temporary directory and removed on exit.

**Keys**
- The picker offers `~/.ssh/*.pub`, a manual path, the keypairs already registered, or no key.
- The file is validated with `ssh-keygen -l`. Keypairs belong to the user, not the project: if
  a keypair with the same fingerprint exists, it is reused. Otherwise a new one is created
  (default name `<user>-<host>-<8 chars of the SHA256 fingerprint>`).
- `--no-key` together with `--no-password` is refused, because the VM could not be reached.

**Boot from volume**

| Path | When | How |
|---|---|---|
| A | The CLI does not require `--image` and supports `volume_type=` in `--block-device`, and the compute microversion is ≥ 2.67 (upstream OSC) | One call: `server create --block-device uuid=<image>,source_type=image,destination_type=volume,boot_index=0,volume_size=N,delete_on_termination=..., volume_type=...`. The root volume is then renamed `<vm>-root` |
| B | Older CLIs, e.g. **RHOSP 17.1 / OSC 5.5.2**, where `server create` requires one of `--image`, `--volume`, `--snapshot` | `volume create <vm>-root --image --size --bootable [--type]`, wait for `available`, then `server create --volume`. Delete on terminate is set after `ACTIVE` with `server volume update --delete-on-termination` (microversion 2.85) |

`--boot-from-volume` is not used: it always keeps the volume and has no volume type. If delete on
terminate cannot be set on path B, the summary and the log say that **the volume will NOT be
deleted with the VM**. If the VM cannot be created, the script offers to delete the volume it
created.

**Other steps**
- **Networks:** project, shared, and external networks with subnets. External networks are
  marked, with a warning when picked as a NIC.
- **Security groups:** the project's `default` unless `--security-group` is given, shown with its
  ingress rules and a warning when TCP 22 is closed. The script never adds rules to any security group.
- **Host:** `--host` needs microversion ≥ 2.74, otherwise `--availability-zone zone:host` is
  used. Both are admin-only, and a refusal is reported clearly.
- **Quota:** `limits show --absolute` covers instances, vCPU, RAM, volumes, and volume GB, and
  `quota show` plus the floating IP count cover floating IPs, all for the whole `--count`.
  Per-volume-type quotas are not checked.
- **Waiting:** polling shows status, task state, and elapsed time.
  - `ERROR` shows the fault and offers to delete what the script created (the VM, a volume not
    deleted with it, the floating IP).
  - A timeout never deletes anything and shows the IDs.

The log (`log/servers/create-vm-*.log`) contains:
- the project, image, distribution, flavor, boot source and volume, networks, security groups,
  keypair and fingerprint, and host;
- every command that changes something (`CMD`);
- a `CREATED kind=<server|volume|keypair|floating-ip> id=...` event right after each
  resource is created (also when the script stops later);
- a `RESULT` for `create-keypair`, `create-volume`, `create-server`, `add-floating-ip`, and
  `cleanup`.

Never logged: passwords, hashes, or user-data.

**Only verifiable on a real cloud:** whether each image's cloud-init applies the user, password,
and key; path B on RHOSP 17.1; and `--host` with a non-admin role.

Environment (mainly for tests): `OSOPS_OS_CMD`, `OSOPS_COMPUTE_API_VERSION` (2.85, lowered to the
cloud maximum), `OSOPS_FZF`, `OSOPS_CURL`, `OSOPS_POLL_INTERVAL` (5), `OSOPS_CREDS_DIR` (`/tmp`),
`OSOPS_TIMEOUT_SEC`.

### Delete Volume (`volumes/delete-volume.sh`)

Deletes Cinder volumes **permanently, including all their snapshots**
(`openstack volume delete --purge`), one at a time, and waits until each volume is really gone.
Requires an admin role and `jq`.

```bash
# From the TUI: no arguments, input mode and confirmation mode are asked interactively.
bash volumes/delete-volume.sh --id 3f2c...-...                 # one volume
bash volumes/delete-volume.sh --file volumes.txt --dry-run     # plan only
bash volumes/delete-volume.sh --file volumes.txt --no-confirm  # full plan + one batch confirmation
```

| Option | Description |
|---|---|
| `--id VOLUME_ID` | One volume (UUID). Cannot be combined with `--file` |
| `--file PATH` | List of volume IDs, one per line. `#` comments, blank lines, CRLF, extra spaces and duplicates are handled; invalid UUIDs are recorded as `SKIPPED (invalid id)` |
| `--no-confirm` | No per-volume prompt: the full plan is shown first, then **one** batch confirmation where you must type the number of volumes to delete (anything else cancels, nothing is deleted) |
| `--dry-run` | Validate everything and print the plan (incl. snapshots and skipped volumes with reasons); never deletes, no lock, no report file |
| `--interval SEC` | Polling interval while waiting for the deletion (default 3) |
| `--timeout MIN` | Time limit per volume (default 10; `90s` for seconds) → `FAILED (timeout, last status=...)` |
| `-h`, `--help` | Show help |

Without `--no-confirm` you are asked for the confirmation mode: per volume (`y` delete, `n` skip
= `DECLINED`, `q` stop the batch; default `n`), or no per-volume confirmation (as `--no-confirm`).

Rules:

- Only volumes with status exactly `available` are deleted. Any other status (`in-use`, `error`,
  `creating`, ...) → `SKIPPED (not available, status=<status>)`. The script never detaches, resets
  state, or uses `--force`.
- Snapshots are listed with `--all-projects` (volumes can belong to any project) and shown before
  the confirmation, because `--purge` deletes them too. A snapshot with a status other than
  `available`/`error` → the volume is `SKIPPED (snapshot <id> status=<status>)`.
- Validation runs again right before each deletion. If the snapshot list changed since it was shown
  (plan or prompt), the volume is skipped (`snapshots changed since plan/confirmation`).
- Project and domain names are resolved once per batch (cached); orphaned ones are shown as
  `<id> (project not found)` / `(domain not found)`.
- Deletion is asynchronous: `SUCCESS` only when `volume show` reports the volume as not found;
  `error_deleting` or timeout → `FAILED`; an API rejection → `FAILED (<API message>)`. Other
  read errors while polling (e.g. HTTP 503) are never counted as deleted.

The final summary lists deleted volumes (ID, name, project, snapshots, size) and a separate
**"Volume yang TIDAK dihapus"** table grouped by reason (not available with the actual status, not
found, invalid id, snapshot status, declined, failed with the error, not processed), plus counts,
snapshots deleted, and GB freed. The exit code is 1 when any volume `FAILED`.

Safety: only one run at a time (`flock` on `log/volumes/delete-volume.lock`); a warning for `--file`
runs outside `tmux`/`screen`; `Ctrl-C` while waiting says the deletion continues in Cinder, records
the volume as `ABORTED` (verify manually), writes a partial summary, and returns to the TUI.

Audit: before deleting, all volume details (ID, name, project ID/name, domain, created_at, status,
size, type) and every snapshot (ID, name, size, created_at) are logged (`VOLUME_INFO`, `SNAPSHOT`),
because they cannot be retrieved after deletion. Each run also writes
`log/volumes/delete-volume-<run_id>-results.tsv` (timestamp, volume_id, name, project_name,
domain_name, created_at, status, size_gb, snapshot_count, snapshot_ids, result, duration_s,
message), one line as soon as each volume is done, including skipped ones.

### Migrate Volume (`volumes/migrate-volume.sh`)

Migrates Cinder volumes to another pool with `cinder migrate <volume> <host@backend#pool>`, one at a
time (or up to 3 in parallel), and monitors `migration_status`, `status` and the volume host until the
migration finishes. Requires an admin role, `jq` and the `cinder` client (python-cinderclient).

```bash
bash volumes/migrate-volume.sh --list-pools                                  # pools + pool x type matrix, read-only
bash volumes/migrate-volume.sh --file vols.txt --dry-run                     # pick a pool per type, plan only
bash volumes/migrate-volume.sh --volumes ID1,ID2 --auto-pool                 # largest matching pool per type
bash volumes/migrate-volume.sh --file vols.txt --pool 'hostgroup@ceph2#ceph2' --no-confirm
```

| Option | Description |
|---|---|
| `--volumes LIST` / `--file PATH` | Volume IDs separated by commas, or a file (one ID per line or comma separated, `#` comments). Without either, IDs are pasted interactively (lines and/or commas; end with an empty line or `Ctrl-D`). CRLF, spaces and duplicates are cleaned; invalid UUIDs → `SKIPPED (invalid id)` |
| `--pool POOL` | One target pool for all volumes (exact `host@backend#pool` from `--list-pools`). Volumes whose type does not match it are skipped |
| (default) | Per volume type: fzf picker (numbered menu without fzf) with the candidate pools — matching, not the source pool of every volume of that type, large enough for the smallest volume — matching pools first, largest free capacity first |
| `--auto-pool` | No picker: the matching pool with the largest free capacity per type (shown in the plan) |
| `--include-uncertain` | Also offer/allow "uncertain" pools (labelled), see below |
| `--list-pools` | Show pools (backend, protocol, thin/thick, free/total GB, over-subscription ratio), the pool x volume type matrix (`OK` / `?` / `-`) and the reasons for `?`, then exit |
| `--allow-in-use` | Allow `in-use` volumes (Nova swap volume) with an extra confirmation |
| `--force-host-copy`, `--lock-volume` | Passed as `--force-host-copy True` / `--lock-volume True`; the script stops if the installed client does not know the option. `--lock-volume` only affects `available` volumes (status `maintenance` during the migration) |
| `--no-confirm` | Full plan, then **one** batch confirmation (type the number of volumes); `in-use` volumes need an extra y/N |
| `--parallel N` | Up to N (max 3) migrations at the same time; all confirmations happen first, then a final y/N. Migrations load the storage backend |
| `--dry-run` | Pre-checks, pool selection and plan only; never calls `cinder migrate`, no lock, no report |
| `--interval SEC` | Polling interval (default 10) |
| `--timeout SEC` | Monitoring limit per volume (default 3600; `90m` for minutes) |

**Authentication:** python-cinderclient reads only `OS_*` variables (`OS_AUTH_URL`, `OS_USERNAME`,
...), not `OS_CLOUD`/`clouds.yaml`. With an RC file that only sets `OS_CLOUD` the migration stops with a
clear message (`--dry-run` / `--list-pools` only warn); the script never switches to another command.
At startup `cinder version-list` is used as an authentication probe (exit code only).

**Pools and matching.** Pools and capabilities are read once per run from the Cinder API
(`GET /scheduler-stats/get_pools?detail=True` through `lib/api.sh`), falling back to
`openstack volume backend pool list --long` (OSC 7.x returns all capabilities; OSC 5.5.2 on RHOSP 17.1
has no such command with volume API v3 and the cloud has no v2 endpoint, so there only the API works;
clients that return fixed columns without `free_capacity_gb` make the affected checks "uncertain"). Volume types and extra specs come from
`openstack volume type list --long`. Matching follows the Cinder scheduler (Wallaby
`CapabilitiesFilter` and `extra_specs_ops`):

- `volume_backend_name` (when set in the type) must equal the pool's value;
- other unscoped or `capabilities:` keys are compared with the pool capability, including the operators
  `=` (numeric ≥), `==`, `!=`, `>=`, `<=`, `s==`, `s!=`, `s<`, `s<=`, `s>`, `s>=`, `<in>`, `<is>`, `<or>`
  (list capabilities match when one element matches);
- `provisioning:type` thin/thick requires the pool's `thin_/thick_provisioning_support`;
- **uncertain** (`?`): a key the pool does not report (Cinder's `CapabilitiesFilter` would reject the
  pool), keys with another scope (vendor keys such as `netapp:...`, used by the driver, not the
  scheduler), or values Cinder cannot compare. Uncertain pools are only offered/allowed with
  `--include-uncertain`. Cinder's scheduler still validates the target when migrating: a rejected pool
  ends as `migration_status=error` before data is copied.

Capacity follows Cinder's `CapacityFilter`: thick = `min(free, total - reserved - provisioned)`;
thin = `(total - reserved) x max_over_subscription_ratio - provisioned` plus the provisioned-ratio check.
Volumes planned to the same pool in the batch are added up. Unknown values (`auto` ratio, missing fields)
give a warning, not a rejection; `infinite`/`unknown` free capacity passes, as in Cinder.

**Pre-checks** (again right before each migration; changes since the plan → `SKIPPED`):
status `available` (or `in-use` with `--allow-in-use`); not multiattach; `migration_status` empty /
`success` / `error` / `deleting`; no snapshots (`--all-projects`); not in a group or consistency group;
`replication_status` empty, `disabled` or `not-capable`; target pool ≠ source pool; type matches the
target; enough capacity. `in-use` volumes need exactly one attached instance in vm_state
`active`/`paused`/`resized` and must not be encrypted (Nova swap volume limits, see the comments in the
script for the Wallaby source references). Encrypted `available` volumes get a warning. Every volume that is
not migrated is listed in **"Volume yang TIDAK dimigrasi"** with its reason.

**Execution.** The active region and the plan (ID, name, project, size, type, status, source → target
pool) are shown before any change. Per-volume confirmation: `y` migrate, `n` skip (`DECLINED`), `c`
change the target pool for this volume (picker), `q` stop the batch. `cinder migrate` always exits 0 —
even when the API rejects the request — so the result is read from its output: only
`Request to migrate volume <id> has been accepted.` counts; `Migration for volume <id> failed: ...` or
unrecognised output → `FAILED`. After acceptance the migration must be seen running within 60 s
(`migration_status` starting/migrating/completing, `updated_at` changed, or host already moved;
`OSOPS_MIGRATE_DETECT_TIMEOUT`), otherwise `FAILED (migrasi tidak terdeteksi berjalan)`.

| Result | Meaning |
|---|---|
| `SUCCESS` | `migration_status=success`, host = target pool, status back to the original (`available`/`in-use`) |
| `FAILED` | `migration_status=error` (with the Cinder user message when available), `success` but host unchanged, request rejected, or not detected |
| `TIMEOUT` | Monitoring stopped after `--timeout`; Cinder has no abort, the migration may still be running (last status in the reason) |
| `ABORTED` | `Ctrl-C` while migrating (monitoring stopped, migration continues), or not processed (`q`, interrupt) |
| `DECLINED` / `SKIPPED` | Declined by the operator / pre-check failed |

`Ctrl-C` never tries to cancel a migration: the summary lists every volume whose migration was
requested and is not finished (also in `--parallel` mode, and volumes interrupted while
`cinder migrate` itself was running) with a check command:
`openstack volume show <id> -c status -c migration_status -c os-vol-host-attr:host`.

Safety and audit: only one run at a time (`flock` on `log/volumes/migrate-volume.lock`); a warning
outside `tmux`/`screen`. Volume details are logged before each migration (`VOLUME_INFO`), status changes
as `MIGRATION_STATUS`, one `log_result` per volume (`TIMEOUT` is logged as `ABORTED` with
`msg="TIMEOUT: ..."` plus a `TIMEOUT` event). Each run writes
`log/volumes/migrate-volume-<run_id>-results.tsv` (permission 600: volume_id, name, size_gb, type,
src_pool, dst_pool, result, duration_s, reason). The exit code is 1 when any volume is `FAILED` or
`TIMEOUT`.

### Upload Image (`images/upload-img.sh`)

Uploads **one** image to Glance in the active region, waits until it is `active`, and verifies it.
Requires an admin role and `jq`; `qemu-img` is optional.

```bash
# From the TUI: no arguments, everything is asked interactively.
bash images/upload-img.sh --file ubuntu-24.04.qcow2 --name ubuntu-24.04 --disk-format qcow2 \
    --visibility public --preset linux --property os_distro=ubuntu --property os_version=24.04
bash images/upload-img.sh --file win2022.qcow2 --name win2022 --disk-format qcow2 \
    --visibility shared --project proj-a --project proj-b --preset windows-uefi --convert-raw
bash images/upload-img.sh --url https://mirror.example.com/cirros.qcow2 --name cirros \
    --disk-format qcow2 --visibility private --project demo --checksum sha512:<hash>
bash images/upload-img.sh --file x.raw --name x --disk-format raw --visibility public --dry-run
```

| Option | Description |
|---|---|
| `--file PATH` / `--url URL` | Source (mutually exclusive). A local file must exist, be readable and not empty. A URL must be `http`/`https` and is only offered when the region supports the `web-download` import method |
| `--name NAME` | Image name (interactive default: file/URL name without extension) |
| `--disk-format FMT` | **Required.** Never detected or guessed (not from content, not from the extension). Interactively, a numbered menu (`raw qcow2 vmdk vhd vhdx vdi iso ploop`, not fzf) must be answered with a number or format name — no default, an empty answer is asked again. A `.img` file can be qcow2 or raw: check with `qemu-img info` yourself if unsure. Any value given here is passed to Glance as-is. Container format is always `bare` |
| `--visibility V` | `public`, `private` (one owner project: `--project`, or typed name/ID), `shared` (owned by the credentials' project; recipients: repeat `--project`, or typed names/IDs separated by commas), `community` (usable by all projects, not listed by default). Interactively a numbered menu with **no default** |
| `--project P` | Project name or ID (names that exist in several domains must use the ID) |
| `--min-disk GB`, `--min-ram MB` | Default `--min-disk`: virtual size from `qemu-img` rounded up to GB |
| `--preset P` | `linux` (`hw_qemu_guest_agent=yes`, `hw_disk_bus=virtio`, interactive: `os_distro`/`os_version`), `windows` (`os_type=windows`, `hw_qemu_guest_agent=yes`), `windows-uefi` (windows + `hw_firmware_type=uefi`, `hw_machine_type=q35`), `none` |
| `--property K=V`, `--tag T` | Repeatable; `--property` overrides preset values |
| `--convert-raw` | Convert to raw with `qemu-img convert -p -f <disk-format> -O raw` before uploading |
| `--tmp-dir PATH` | Where the converted file is written (default `${TMPDIR:-/tmp}`) |
| `--checksum ALGO:HASH` | Expected hash (`md5`, `sha1`, `sha224`, `sha256`, `sha384`, `sha512`). URL: compared with Glance's hash after import. File: checked against the local file before uploading |
| `--interval SEC`, `--timeout MIN` | Polling interval (default 5) and time limit until `active` (default 60; `90s` for seconds) |
| `--dry-run` | Detection, validation, format/project selection, duplicate check and summary, plus the OpenStack commands that would run. No conversion, upload, sharing or rotation |
| `-h`, `--help` | Show help |

Choices (disk format, visibility, preset) use numbered menus that stay on screen — answer with a
number or a name; disk format and visibility have no default. Project prompts accept a name or ID
(`?` lists projects with their domain); unknown or ambiguous names are asked again.
Run with arguments, only required values that are missing are asked for (source, name, disk format,
visibility, projects, duplicate action). Optional values (conversion, min-disk/min-ram, preset,
`os_distro`/`os_version`) are asked only when the script runs without arguments.

Flow:

1. **Region capabilities** (shown at start, never fatal): region and auth host, maximum Glance API
   version (`os_hidden` needs ≥ 2.7), import methods (`web-download`). The Glance storage backend
   is not detected.
2. **Virtual size**: with `qemu-img`, a local file and a format other than `iso`,
   `qemu-img info -f <disk-format>` sets the default `--min-disk` (`vhd` is passed to qemu-img as
   `vpc`, `ploop` as `parallels`). If qemu-img cannot read the file as that format, a warning says
   the file may not match the chosen format; the upload is not blocked.
3. **Conversion to raw** (offered only with `qemu-img`, a local file, and a format other than
   `raw`/`iso`): recommended for **Ceph RBD** backends (copy-on-write clones); for other backends
   (file, swift, cinder) the original format is usually smaller and faster to upload. Free space in
   `--tmp-dir` must be at least virtual size + 5% (min. 1 GiB). The temporary file is always removed
   (success, failure, `Ctrl-C`).
4. **Duplicate names**: images with the same name (including hidden ones when supported) are listed
   with ID, owner, visibility, status and created_at. Choose `a` cancel, `c` continue with a
   duplicate name, or `r` **rotate**: after the new image is `active` and verified, older images of
   the same owner are renamed to `<name>-<YYYYMMDD of created_at>` (suffix `-2`, `-3`… if taken) and
   hidden (`os_hidden=true`, if supported). Rotation never runs when the upload fails. With `c`,
   the final summary shows the uploaded image ID next to the IDs of the other images with the same
   name. The OpenStack client looks up the name before uploading and refuses when more than one
   image with that name is visible; the script then shows the reserved ID (not created) and the
   duplicate IDs.
5. **Summary and one `y/N` confirmation** — always shows the region. Outside `tmux`/`screen`, files
   larger than 5 GiB get a warning that an SSH disconnect stops the upload.
6. **Upload**: `openstack image create --id <uuid> ... --file <path> --progress`. The image ID is
   generated by the script and reserved with `--id`, so the output (the progress bar) is never
   captured. URL: an empty image is created, then `openstack image import --method web-download`
   (no progress bar). The script then polls until `active` (`killed`/`deleted`, a failed import
   (`os_glance_failed_import`) or the timeout → failed), with status and elapsed time on one line.
7. **Verification**: Glance's `size` and `os_hash_algo`/`os_hash_value` are compared with the
   uploaded file (the converted file when converted). If they differ but Glance changed the
   `disk_format` (conversion during import in that region), it is a warning; otherwise
   `FAILED (checksum mismatch)` and you are offered to delete the image.
8. **Sharing** (`shared`): `openstack image add project` per recipient. Members stay `pending` until
   the recipient project accepts with its own credentials: `openstack image set --accept <image_id>`
   (the instruction is shown and logged). The script does not accept on the recipient's behalf:
   `openstack image set --accept --project <p>` also changes the image owner to `<p>`.

On failure or `Ctrl-C` during the upload, an image left in `queued`/`saving`/`importing`/`killed` is
detected and you are offered to delete it (after `Ctrl-C` the prompt times out after 60 s → kept).
The final summary shows image ID, name, status, disk format, visibility, owner, recipients with
member status, hash, size, verification result and the log path.

Audit: capabilities, source, chosen disk format, `qemu-img info` result or warning, conversion
(duration, size before/after), all image parameters, decisions, and commands are logged; the progress
bar is not (only upload start, end and duration). `RESULT` lines: `action=upload-image` (`name`,
`region`, `disk_format`, `visibility`, `owner`, `size`, `hash`, `duration`, `msg`), `share-image`,
`rotate-image`, `cleanup-image`. Credentials in a URL (`user:pass@`, query parameters such as
`token`, `signature`, `key`) are masked (`***`) on screen and in the log.

### Collect Public Floating IPs (`network/collect-public-fip.sh`)

Read-only. Collects the floating IPs allocated from the chosen public (external) networks — from
every subnet of the network, all statuses by default or only `ACTIVE` / `DOWN` with `--status` — and
writes one CSV file per network. Built for hundreds to thousands of
floating IPs: data is fetched in bulk and joined with `jq`, never one CLI call per floating IP (except
the parallel `cli` method). Requires an admin role and `jq`; `curl` is optional.

```bash
# From the TUI: no arguments, networks are picked interactively.
network/collect-public-fip.sh

# Directly / from cron (no terminal: --network is required)
network/collect-public-fip.sh --network public --output-dir /var/tmp/fip
network/collect-public-fip.sh --network public --network PUB-01 --method cli --parallel 16
network/collect-public-fip.sh --network public --status down
```

Cron example (load the RC file first; output and log paths must be writable by the cron user):

```cron
15 2 * * * . /root/adminrc && /opt/openstack-ops-toolkit/network/collect-public-fip.sh --network public --output-dir /var/tmp/fip
# Daily report of DOWN floating IPs only (fip-public-down-<timestamp>.csv)
30 2 * * * . /root/adminrc && /opt/openstack-ops-toolkit/network/collect-public-fip.sh --network public --status down --output-dir /var/tmp/fip
```

| Option | Meaning |
|---|---|
| `--network N` | Public network, name or ID (repeatable). Skips the picker and the pattern, but the network must be external; an ambiguous name is an error (use the ID) |
| `--pattern TEXT` | Name pattern for the picker (jq regex, case-insensitive; default `pub`, so `pub`, `Pub`, `PUB-01`, `public` all match) |
| `--output-dir PATH` | Output directory (default `/tmp`; must already exist) |
| `--method M` | `auto` (default), `api`, or `cli` (see below) |
| `--parallel N` | Parallel processes for the `cli` method (default 8, 1–64) |
| `--status S` | `all` (default: every status, including `ERROR` and unknown ones), `active` (only `ACTIVE`), or `down` (only `DOWN`); case-insensitive. Without it, the picker mode asks after the networks are chosen (Enter = `all`); with `--network` and no `--status`, `all` is used without asking (same as before, also from cron). An invalid value is an error listing the accepted values |

**Network selection.** `network list --external --long` is filtered by `--pattern`; internal networks
never appear, even if their name matches. The picker (fzf multi-select with `TAB`, or a numbered menu
accepting `1,3` / `all` when fzf is missing) shows name, ID, shared, and number of subnets. When nothing
matches, all external networks are listed and the script exits with 1.

**Data retrieval methods.** The method actually used (and the fallback reason) is shown and logged.

| Method | How |
|---|---|
| `auto` | `floating ip list --long` if it already contains `port_details`, `created_at`, `updated_at` (it does not in OSC 7.1.2), otherwise `api`; if `api` is not possible (no `curl`, no endpoint, token error, HTTP error) → `cli` |
| `api` | `GET /v2.0/floatingips?floating_network_id=<id>` with `curl`, following `floatingips_links` (`rel=next`). Token from `token issue`, endpoint from `catalog show network` for `OS_REGION_NAME` and `OS_INTERFACE` (default `public`). The token is passed to curl as a config on stdin (`-K -`), never as an argument or file, and never logged. `OS_CACERT`, `OS_CERT`/`OS_KEY`, `OS_INSECURE` are honoured |
| `cli` | `floating ip list --network <id>` for the IDs, then `floating ip show -f json` per ID in parallel (`xargs -P`), with progress |

**Status filter.** The final filter is the same `jq` step for every method, so `auto`, `api`, and `cli`
give identical rows. As an optimization `floating ip list` also gets `--status ACTIVE|DOWN` (OSC 7.1.2
supports it), so `cli` only runs `floating ip show` for floating IPs that pass the filter. The `api`
method fetches all floating IPs of the network (no extra cost), so the summary also shows the total
before the filter per status; after a server-side filter (`list`, `cli`) it shows "tidak diketahui".
Instance ID/name rules do not depend on the filter (a `DOWN` floating IP still shows its instance).

If the region does not have the `fip-port-details` extension, port owners are fetched in bulk
(`GET /v2.0/ports?id=...` in batches of 50, or parallel `port show` for `cli`).

**Name resolution.** Project names: one `project list` (unknown → `<project_id> (not found)`).
Instance names: for up to 20 unique instances `server show` per ID, otherwise one
`server list --all-projects` (all pages; `--limit` is not used because it disables pagination).
Deleted instances / orphan ports → `(not found)`. Instance ID and name are filled only when
`port_details.device_owner` starts with `compute:` (any availability zone), independent of the floating
IP status (a `DOWN` floating IP still shows its instance); routers, load balancers, and unassociated
floating IPs leave both columns empty.

**CSV.** `<output-dir>/fip-<network-name>-<YYYYmmdd-HHMMSS>.csv` for `--status all`, and
`<output-dir>/fip-<network-name>-<active|down>-<YYYYmmdd-HHMMSS>.csv` otherwise (name sanitized), created
with permission `600` and never overwritten. When nothing matches the filter the CSV contains only the
header (and the summary says so). Rows are produced with `jq @csv` (commas and quotes escaped),
sorted by IP address numerically; `Created At` / `Updated At` are the API values (ISO 8601).

```
Floating ID,Floating IP Address,Project Name,Status,Instance ID,Instance Name,Created At,Updated At
```

**Summary** per network: region, method, status filter (with `active`/`down`: total before the filter
per status when known), number of floating IPs per status (with `all`: `ERROR`/other statuses counted
separately), associated to an instance, to a non-instance (router/LB/...), unassociated, instances
`(not found)`, duration, CSV path, and the number of floating IPs written to the CSV. Exit
code 1 when any network failed (incomplete data still produces a CSV, marked `FAILED` in the log).

Audit: pattern, chosen networks, method and fallback reason, API pages and counts, lookups, and one
`RESULT action=collect-public-fip` per network (`resource=<network_id>`, `name`, `method`, `count` =
rows written after the filter, `file`, `duration`, `msg`, `status_filter`, `count_before_filter` or `-`).
`status_filter` is also in the `INPUT` line (and a `DECISION` line when chosen at the prompt). Neither the token nor CSV contents are logged.

Environment: `OSOPS_CURL`, `OSOPS_FZF` (command overrides), `OSOPS_COMPUTE_API_VERSION` (default
`2.1`), `OSOPS_FIP_PAGE_LIMIT` (page size for the API, default none).

### List Instances by Host (`servers/list-instances-by-host.sh`)

Read-only preparation for compute maintenance: lists **all** instances (all projects) on the chosen
compute hosts with their owner (project and domain), so customers can be notified before their VMs are
moved. Per host it writes a CSV and an `.ids` file that is directly usable as input for
`servers/live-migrate.sh --file`. It never migrates anything. Requires an admin role and `jq`; `curl`
is optional.

```bash
# From the TUI: no arguments, hosts are picked interactively and extra columns are asked (default no).
servers/list-instances-by-host.sh

# Directly / from cron (no terminal: --host is required)
servers/list-instances-by-host.sh --host compute-07 --output-dir /var/tmp/maint
servers/list-instances-by-host.sh --host compute-07 --host compute-08 --extended
```

Maintenance flow:

```bash
# 1. List instances and owners on the host
servers/list-instances-by-host.sh --host compute-07 --output-dir /var/tmp/maint
# 2. Notify the customers: CSV grouped by Project Name (summary shows instances per project/domain)
# 3. Move the VMs (after the maintenance notice), using the generated ID list
servers/live-migrate.sh --file /var/tmp/maint/instances-compute-07-20261012-090000.ids
```

| Option | Meaning |
|---|---|
| `--host HOST` | Compute host (repeatable; skips the picker). Must be a `nova-compute` host; a unique short name (before the first dot) is accepted. Unknown or ambiguous hosts are skipped with a message (`SKIPPED` in the log) |
| `--extended` | Extra columns after the six default ones |
| `--output-dir PATH` | Output directory (default `/tmp`; must already exist) |
| `--method M` | `auto` (default), `api`, or `cli` (see below) |
| `--parallel N` | Parallel processes for the `cli` method (default 8, 1–64) |

**Host selection.** All `nova-compute` services are shown — **no status filter**: a host under
maintenance is often already `disabled`, and a broken host can be `down`. The picker (fzf multi-select
with `TAB`, or a numbered menu accepting `1,3` / `all`) shows Host, Zone, Status, State, and the disabled
reason. Each host gets its own files.

**Data retrieval methods.** The method used (and the fallback reason) is shown and logged.

| Method | How |
|---|---|
| `auto` | Default columns: one `server list --all-projects --long` for the **whole cloud** (filtered per host with `jq`, reused for every selected host), if it contains ID, name, and project ID. With `--extended` (flavor details and floating IP markers are not in `server list`) or an incomplete list: `api`; if `api` is not possible → `cli` |
| `api` | `GET /servers/detail?all_tenants=1&host=<host>` (host filtered by Nova) with `curl` through `lib/api.sh`, header `OpenStack-API-Version: compute 2.47` so flavor vCPU/RAM/name are embedded (no flavor lookup, works for deleted flavors), following `servers_links` |
| `cli` | IDs from the whole-cloud `server list`, then `server show -f json` per instance in parallel (`xargs -P`) with progress; one `floating ip list` marks floating addresses |

`openstack server list --host` is **not** used: with OSC 7.1.2 / openstacksdk 4.0.0 it always returns an
empty list (the SDK filters again on the client side on the wrong attribute). All methods fetch every
page (Nova returns at most 1000 servers per request by default). If the cloud's maximum compute
microversion is below 2.47, 2.1 is used: the Flavor column then holds the flavor ID and vCPU/RAM stay
empty (with a warning).

**Owners.** One `project list --long` and one `domain list`, joined with `jq`. Orphan instances (project
deleted, VM still there) → Project Name `(not found)`, empty domain; unknown domain → `(not found)`.
If the project or domain lookup fails the cells say `(lookup failed)` and the host is `FAILED`.

**CSV.** `<output-dir>/instances-<host>-<YYYYmmdd-HHMMSS>.csv` (host name sanitized), permission `600`,
never overwritten, rows produced with `jq @csv`, sorted by Project Name then Instance Name
(case-insensitive). A host without instances still gets a header-only CSV.

```
Instance ID,Instance Name,Project ID,Project Name,Domain ID,Domain Name
```

With `--extended`, appended after the six default columns:

```
Status,Power State,Flavor,vCPU,RAM (MB),IP Addresses,Availability Zone
```

Power State is text (`Running`, `Shutdown`, `Paused`, `Crashed`, `Suspended`, `NOSTATE`); IP Addresses
are grouped per network with a floating marker, e.g. `net-a: 10.0.0.5, 172.24.4.28 (floating); net-b: 192.168.1.9`.

**`.ids` file.** Same base name with `.ids`, permission `600`: a comment line
`# host=<host> generated=<ISO8601> count=<n> source=list-instances-by-host`, then one instance ID per line
in CSV order — the format of `servers/live-migrate.sh --file` (verified in the tests with live-migrate's
own parser).

**Summary** per host: service status/state, method, duration, total instances, count per status (and per
power state with `--extended`), a table of instances per project (Project Name, Domain Name, count —
the customers to contact), the number of orphan instances (highlighted), the CSV and `.ids` paths with the
`live-migrate.sh --file` hint, and a reminder that the data is a snapshot (VMs may be migrating). With
several hosts, a grand total (instances, unique projects, orphans) follows. Exit code 1 when any host
failed.

Audit: chosen hosts, `--extended`, method and fallback reason, API pages, lookups, and one
`RESULT action=list-instances-by-host` per host (`resource=<host>`, `count`, `orphans`, `file`,
`ids_file`, `duration`, `msg`). Neither the token nor CSV contents are logged.

Environment: `OSOPS_CURL`, `OSOPS_FZF` (command overrides), `OSOPS_COMPUTE_API_VERSION` (default
`2.47`), `OSOPS_SERVER_PAGE_LIMIT` (page size for the API, default none).

### Search Instance (`servers/search-instance.sh`)

Read-only search for instances **by name or ID across all projects**, showing project, domain,
fixed IPs, floating IPs, and attached volumes directly. Requires an admin role and `jq`; `curl` is optional.

```bash
servers/search-instance.sh                          # interactive (TUI): asks, then offers the next search
servers/search-instance.sh web.01                   # substring, case-insensitive, literal
servers/search-instance.sh 3F2B1C4D-0000-4000-8000-00000000ABCD   # full UUID → one "server show" (lowercased)
servers/search-instance.sh --exact web-01 --detail
servers/search-instance.sh --regex '^db-(a|b)[0-9]+$' --project acme --csv
servers/search-instance.sh --project acme --ids /tmp/acme.ids db   # input for live-migrate.sh --file
```

| Option | Meaning |
|---|---|
| `--exact` | Exact name (case-sensitive) |
| `--regex` | Raw regex, jq/Oniguruma syntax, case-sensitive (`(?i)` for insensitive). Always fetches the full instance list (narrowed by `--project`) |
| `--project NAME\|ID` | Narrow to one project; a name used in more than one domain is rejected (use the ID) |
| `--limit N` | Results shown, default 50 (1-1000). More: `ditampilkan X dari Y hasil; CSV/.ids hanya memuat X` |
| `--detail` | Detail view per instance (automatic for exactly one result) |
| `--csv` / `--csv=PATH` | CSV to `/tmp/search-instance-<YYYYmmdd-HHMMSS>.csv` / `PATH` (a separate `--csv PATH` would be read as a second query and is rejected) |
| `--ids PATH` | Instance IDs in the `servers/live-migrate.sh --file` format |

- **Name filter.** Nova treats `name` as an unanchored regex evaluated by the database: MySQL/MariaDB
  `REGEXP` (case sensitivity follows the column collation; Nova escapes every `|`), PostgreSQL `~`
  (case-sensitive). OSC 7.1.2 / openstacksdk 4.0.0 passes `name` to the server without client-side
  filtering (unlike `--host`). The script therefore never sends the user's query as a regex: it sends
  the longest `[A-Za-z0-9_-]` run with every letter as `[xX]` (`web.01` → `[wW][eE][bB]`), which is a
  superset on every backend, and applies the real semantics in `jq`. Queries without such a run (e.g.
  only non-ASCII letters) and `--regex` fetch the full list. Not supported: a Nova database other than
  MySQL/PostgreSQL/sqlite (Nova then uses `LIKE`).
- **Data in bulk** (no `server show`/`port list` per instance): `server list --all-projects --long`
  (all pages) or one `server show` for a UUID; ports of the shown instances via
  `GET /v2.0/ports?device_id=..&device_id=..` in batches of 50 and floating IPs via
  `GET /v2.0/floatingips?port_id=..` (`lib/api.sh`); `network list`, `project list --long`, and
  `domain list` once per run. Without the Neutron API: `port list --device-id` per shown instance
  (max 4 in parallel, with a notice; OSC `port list` never returns `device_id`/`network_id`, so a single
  bulk call cannot be joined), the network from one `subnet list`, and one `floating ip list --long`.
- **Volumes**: Cinder cannot filter volumes by server, so one paginated `GET volumes/detail?all_tenants=1`
  (catalog `volumev3`, else `block-storage`) per search with results, joined on
  `attachments[].server_id` (multi-attach volumes appear on every instance). Fallback (with a notice):
  `volume list --all-projects --long` (its `Attached to` is the raw attachment list in `-f json`). The
  table shows the number of volumes (*Volumes*); the detail view shows ID, Name, Device, Size, Type,
  Status, and Bootable per volume, sorted by device. A region without a volume service shows `n/a`
  (exit 0); a failed volume lookup is `(lookup failed)` with exit code 1. The CSV is unchanged.
- **UUID not found**: OSC's `No server with a name or ID of '<id>' exists.`, or, when the message
  differs, `GET /servers/<id>` answering 404. Anything else (5xx, auth) is an error (exit 1).
- A project/domain that no longer exists is `(not found: <id>)`; a failed lookup is
  `(lookup failed: <id>)` with a warning and exit code 1. Instances without ports or floating IPs show `-`.
  IPv6 addresses are shown in canonical form (`lib/netinfo.sh`).
- *Created* is `-` when the OSC version cannot return `Created At` in `server list`. *Host* is the
  `Host` column of `server list` (OSC 7.x: hypervisor hostname) or `OS-EXT-SRV-ATTR:host` for a UUID.
- CSV (permission 600, never overwrites; no file when there are no results), one row per fixed IP:

```
Instance ID,Instance Name,Status,Host,Project ID,Project Name,Domain ID,Domain Name,Network,Port ID,Fixed IP,Floating IP
```

- Interactive mode: options apply to every search; an empty answer or `q` ends it. Explicit
  `--csv=PATH` / `--ids PATH` are used for the first search, later searches get `-2`, `-3`, ...

Audit: options, region, microversion, per search the mode, query, project, and limit (`INPUT`), the
server-side name filter, `RESULT action=lookup` with `count`/`shown`/`truncated`, lookups including
volumes (counts only),
output file paths, and `SEARCH_SUMMARY`. No IPs or instance details are logged.
Environment: `OSOPS_CURL`, `OSOPS_COMPUTE_API_VERSION` (default 2.47), `OSOPS_SEARCH_BATCH` (IDs per
API request, default 50), `OSOPS_SEARCH_OUTPUT_DIR` (default `/tmp`).

### IP Information (`network/get-ip-info.sh`)

Read-only lookup of **who uses an IP**: floating IPs and fixed IPs on ports (instance private IPs, router
gateways/interfaces, DHCP, load balancer VIPs, ...) across all projects. Requires an admin role and `jq`;
`curl` is optional. Replaces `network/get-float-ip-info.sh` (see *Rename* below).

```bash
# From the TUI: no arguments, input source (one IP / file) and CSV are asked.
network/get-ip-info.sh

# Directly / from cron
network/get-ip-info.sh --ip 10.0.0.5
network/get-ip-info.sh --ip 10.0.0.5 --ip 203.0.113.10 --project acme
network/get-ip-info.sh --file ips.txt --csv --output-dir /var/tmp
network/get-ip-info.sh --file ips.txt --deep --csv
```

| Option | Meaning |
|---|---|
| `--ip IP` | IP to look up (IPv4/IPv6, repeatable) |
| `--file PATH` | One IP per line; `#` comments, blank lines, CRLF, and duplicates are handled |
| `--network N`, `--project P` | Limit to a network / project (name or ID; ambiguous names are rejected) |
| `--deep` | Also search allowed address pairs of all ports (exact address, or an IPv4 CIDR containing the IP) |
| `--csv`, `--output-dir PATH` | Write a CSV (default directory `/tmp`) |
| `--method auto\|api\|cli` | How ports and floating IPs are fetched (default `auto`: Neutron API with `curl`, otherwise CLI) |
| `--parallel N` | Parallel `show` calls for the CLI method (default 8) |

**Match types** — one IP can have several matches, all shown:

| Match Type | Meaning |
|---|---|
| `FLOATING_IP` | A floating IP with this address, with its associated port, fixed IP, and device |
| `FIXED_IP` | A port with this fixed IP, plus the floating IP associated to that port and IP |
| `ALLOWED_ADDRESS_PAIR` | Only with `--deep`: a port that allows this address (exact or CIDR) |
| `SUBNET_ONLY` | No port, but the IP is inside a subnet CIDR; *Device Type* says `No port (in allocation pool)`, `No port (outside allocation pool)`, or `No port (subnet gateway IP)` |
| `NOT_FOUND` | No match and no subnet (IPv6 is not searched in subnets) |
| `INVALID` | Not a valid IPv4/IPv6 address (not searched) |

**Private IPs can match several times**: the same CIDR is often used in many projects, so `10.0.0.5`
can be a VM in project A and a router port in project B. All matches are listed, each with its network,
project, and domain. Narrow down with `--network` / `--project`.

**Device type** comes from the port's `device_owner`: `compute:*` → `Instance` (name, status, compute
host; `Load balancer amphora` when the server name starts with `amphora-`), `network:router_gateway` →
`Router gateway`, `network:router_interface*` / `network:ha_router_replicated_interface` →
`Router interface` (router name), `network:dhcp` → `DHCP`, `network:floatingip_agent_gateway` →
`DVR FIP gateway`, `Octavia` → `Load balancer VIP` (load balancer name when the Octavia OSC plugin is
installed, otherwise the port name, which contains the load balancer ID), `network:distributed` →
`Distributed (metadata)`, empty → `Unattached port`, anything else as is. A floating IP without a port
is `Not associated`. The rules live in `lib/netinfo.sh` and can be reused by other scripts.

**Strategy**: up to 20 IPs are looked up one by one with server-side filters; more IPs fetch all
floating IPs and ports once and match locally (with progress). Both give the same output (verified in
the tests). With `--deep` all ports are always fetched; with the CLI method this means one `port show`
per port — the script shows the number of ports and an estimate and asks for confirmation (in a
terminal; without a terminal it only warns). Prefer the API method for `--deep`.

**CSV** (`<output-dir>/ip-info-<YYYYmmdd-HHMMSS>.csv`, permission 600, never overwrites): one row per
match in input order; an IP without a match is still one row.

```
Query IP,Match Type,Device Type,Device ID,Device Name,Compute Host,Port ID,MAC Address,Port Status,Network Name,Subnet CIDR,Fixed IP,Floating IP ID,Floating IP,Floating IP Status,Project ID,Project Name,Domain Name,Created At,Updated At
```

For `FLOATING_IP` rows the port columns (port, MAC, network, subnet, fixed IP) describe the associated
port; for an unassociated floating IP *Network Name* is the floating IP's network. *Created/Updated* are
those of the floating IP (`FLOATING_IP`) or port (`FIXED_IP`, `ALLOWED_ADDRESS_PAIR`).

Exit code: 0 done; 1 on errors or incomplete lookups (marked `(lookup failed)`), and — as in the old
script — when a single IP is `NOT_FOUND` or `INVALID`. Audit: input source and counts
(valid/invalid/duplicate), filters, `--deep`, strategy and method, one `RESULT action=lookup` per IP
(`matches`, `types`), and a `SUMMARY` with counts per match type, duration, and CSV path.

Environment: `OSOPS_CURL`, `OSOPS_COMPUTE_API_VERSION` (default `2.1`), `OSOPS_IPINFO_PER_IP_MAX`
(default 20), `OSOPS_IPINFO_STRATEGY` (`auto` / `per-ip` / `bulk`).

**Rename** — this script was `network/get-float-ip-info.sh` (*Floating IP Information*), which only
looked up floating IPs through an interactive menu. Mapping: menu *1. Single Floating IP* → `--ip IP`
(or choose 1 in the prompt); *2. Floating IP List (file → CSV)* → `--file PATH --csv` (or choose 2; CSV
defaults to yes). The CSV columns and file name (`floating-ip-info-*.csv` → `ip-info-*.csv`) changed.
There is no compatibility shim at the old path:

- direct calls of `network/get-float-ip-info.sh` must use `network/get-ip-info.sh`;
- `./install.sh` removes the old installed copy (only paths listed in `RENAMED_SCRIPTS` /
  `REMOVED_SCRIPTS` in `install.sh` are ever removed; other files, e.g. custom scripts, are kept) and
  reports `scripts.env` entries that still point to the old path, with the replacement line — the file
  itself is not changed. Without an update, such an entry shows `⚠️ script tidak ditemukan`;
- old logs stay in `log/network/get-float-ip-info-*.log`; new runs log to `get-ip-info-*.log`.

### List Routers (`network/list-routers.sh`)

Read-only export of **all routers in the active region** (all projects) with their public gateway
IPs, public network, project, and domain to a CSV. Requires an admin role and `jq`; `curl` is optional.
No prompts, so it also runs from cron.

```bash
network/list-routers.sh                         # auto method, /tmp/list-routers-<region>-<ts>.csv
network/list-routers.sh --with-gateway-only
network/list-routers.sh --extended --output /var/tmp/routers.csv
```

| Option | Meaning |
|---|---|
| `--method auto\|api\|cli` | `cli`: `router list --long -f json`; fails with a clear message when its gateway info is incomplete. `api`: `GET /v2.0/routers` with `curl` (`lib/api.sh`, pagination). `auto` (default): `cli` when complete, otherwise `api`; always `api` with `--extended` |
| `--output PATH` | CSV path (must not exist; the directory must exist) |
| `--extended` | Add `Project ID,Domain ID,Public Network ID,Status,Admin State,SNAT,HA,Distributed,Created At,Updated At` |
| `--with-gateway-only` | Only write routers that have an external gateway (the summary still counts all) |

```
Router ID,Router Name,Public IP,Public Network Name,Project Name,Domain Name
```

- *Public IP*: all `external_gateway_info.external_fixed_ips` addresses joined with `;`, IPv4 first
  (numeric order), then IPv6 in canonical form (`lib/netinfo.sh`). Routers without a gateway are kept,
  with *Public IP* and *Public Network Name* empty.
- Data is fetched in bulk and joined with `jq` (no `router show` per router): routers, `network list`
  (includes external networks owned by other projects), `project list --long` (domain ID), and
  `domain list`. Neutron returns the routers of all projects to an admin; OSC has no `--all-projects` for
  routers and none is needed. The tests check that `cli` and `api` return the same routers.
- A project, domain, or network that no longer exists is written as `(not found: <id>)` (the domain of a
  deleted project is unknown and stays empty); a failed lookup (e.g. 403/503) is
  `(lookup failed: <id>)`, the CSV is still written, and the exit code is 1.
- *Admin State* is `UP`/`DOWN`; *SNAT*, *HA*, *Distributed* are `true`/`false`, or empty when the field
  does not exist in the region (no `l3-ha` / `dvr` extension) or the router has no gateway (SNAT).
- `router list` never shows `created_at`/`updated_at` (OSC 5.5.x and 7.1.x), so `--extended` needs the
  API: `--method cli --extended` is rejected.
- Rows are sorted by project name, router name, router ID. The file is created with permission 600 and
  never overwrites an existing file. Without `OS_REGION_NAME` (e.g. `OS_CLOUD`), the region comes from
  the network endpoint in the catalog when there is only one, otherwise `unknown`.

Audit: options, region, method (and why `auto` chose it), one `RESULT action=lookup` each for routers,
networks, projects, and domains, and a `SUMMARY` with counts and the CSV path (no router data).
Environment: `OSOPS_CURL`, `OSOPS_ROUTER_PAGE_LIMIT` (API page size, default none),
`OSOPS_ROUTERS_OUTPUT_DIR` (default `/tmp`).

### Collect sosreport (`rhosp/collect-sosreport.sh`)

Collects `sosreport` from selected **Red Hat OpenStack Platform 17.1** nodes and copies the
archives to the undercloud. Modifies resources: **yes** — the cluster property `stonith-enabled`
(temporarily, only when needed). Run it **on the undercloud as user `stack`**; overcloud nodes are
reached over SSH as the inventory user (`ansible_ssh_user`, default `tripleo-admin`, key
`~/.ssh/id_rsa`). It does not use the OpenStack API (the launcher still asks for an RC file at
start — `~/stackrc` works). Marked `@platform: rhosp`: on a host without `/etc/rhosp-release` the TUI
shows it as `Collect sosreport (rhosp only)` and does not run it; the script checks again itself.

```bash
# From the TUI: no arguments — the Case ID is asked, nodes are picked in a picker (fzf multi-select or numbered menu)
# with entries such as "[semua Controller]", "[semua ComputeInstanceHA]" and "Undercloud (lokal)".
rhosp/collect-sosreport.sh

# Directly
rhosp/collect-sosreport.sh --node overcloud-controller-0 --node overcloud-computeiha-1
rhosp/collect-sosreport.sh --role Controller --include-undercloud --case-id 04123456
rhosp/collect-sosreport.sh --role ComputeInstanceHA --parallel 2 --dest /var/tmp/sos --keep-remote
rhosp/collect-sosreport.sh --role Controller --dry-run
```

| Option | Description |
|---|---|
| `--inventory PATH` | Inventory file (skips the search below) |
| `--node HOST`, `--role ROLE` | Target nodes (repeatable, case-insensitive). Unknown names are skipped with a message |
| `--include-undercloud` | Also collect from the undercloud (run locally) |
| `--case-id ID` | Red Hat case ID, added as `--case-id ID` to the sosreport command. Without this option the Case ID is asked at start (empty answer = no `--case-id`) |
| `--dest DIR` | Destination directory on the undercloud (default `/tmp`; must already exist) |
| `--parallel N` | Nodes collected at the same time (default 1, to keep load on cluster nodes low) |
| `--timeout MIN` | sosreport time limit per node (default 60) |
| `--keep-remote` | Do not offer to delete the sosreport files on the nodes |
| `--dry-run` | Steps up to reading the fencing value, then the plan; no change, no sosreport, no copy, no lock, no state file |

**Inventory** — searched in this order: `--inventory`, `/home/stack/inventory.yaml`, then
`/home/stack/overcloud-deploy/*/tripleo-ansible-inventory.yaml` (with more than one stack, the stack
is chosen by name). It is read with `ansible-inventory -i <file> --list` and `jq`. Overcloud hosts
are the members of `allovercloud`; the role is the hostvar `tripleo_role_name`; the undercloud is
recognised by the group name `Undercloud` (its `ansible_ssh_private_key_file` does not apply to
overcloud nodes). Only hostname, role, `ansible_host`, user, key path, port,
`canonical_hostname`, `ctlplane_ip`, and `ctlplane_hostname` are taken from hostvars — the
inventory (which contains secrets such as `overcloud_admin_password`) is never printed or logged.

**SSH** — `BatchMode=yes`, `ConnectTimeout=10`, `ServerAliveInterval=15`. Hosts whose key is
already in `known_hosts` use `StrictHostKeyChecking=yes`; unknown hosts are listed once and, after
one confirmation, use `accept-new` (fingerprint logged). A changed host key is never overwritten:
the node is `SKIPPED (host key mismatch)`.

**Address fallback (ctlplane)** — nodes are reached through `ansible_host`. When the connection to
it fails (connect timeout, connection refused, no route, name resolution — *not* failed
authentication or a host key mismatch, which are the same host), the address of the ctlplane
segment is tried: `ctlplane_ip`, then `ctlplane_hostname` (only values that differ from
`ansible_host`; a hostname that resolves only to an address already tried is skipped). The
remote command never ran on a failed connection, so retrying is safe. The host key is still
verified against the `known_hosts` entry of `ansible_host` (`HostKeyAlias`), so no new key
confirmation is needed and a different key is rejected. The working address is used for every
later connection to that node (SSH and SCP, also from parallel workers), shown once
(`<node>: ansible_host <ip> tidak bisa dihubungi, memakai alamat ctlplane <addr>`), and logged
(`SSH_FALLBACK ... result=SUCCESS|FAILED`, `addr=` in `PRECHECK` / `DISCOVERY`). If every address
fails, the node is skipped as `unreachable`.

**Pre-check** (one SSH call per node): `/etc/rhosp-release` (a different version than the
undercloud is a warning), `rpm -q sos`, `sos` present, passwordless `sudo`, free space in
`/var/tmp` (< 5 GiB: asked per node, < 1 GiB: `SKIPPED (insufficient disk)`), and the node clock
(start time for the file search). Free space in `--dest` below 2 GiB per node is a warning.

**Command on every node** (wrapped in `timeout`):

```
sudo sos report --batch --all-logs --threads=1 [--case-id ID]
```

`sos report` is used instead of the old `sosreport` command: on RHEL 9 with sos ≥ 4.10,
`/usr/sbin/sosreport` only prints `sosreport binary is deprecated, use 'sos report' instead`
and exits 1.

**When fencing is disabled** — only when a selected node is a member of the Pacemaker cluster:
a Pacemaker node (controller) or a **Pacemaker remote node, which with Instance HA means every
`ComputeInstanceHA` compute**. Membership comes from `sudo pcs status nodes` on the first reachable
controller (inventory group `pacemaker`); names are matched against the inventory hostname,
`canonical_hostname`, and `ansible_host` (short names, case-insensitive), so guest bundles such as
`galera-bundle-0` are not counted. Offline nodes and failed resource actions are shown, and an
unhealthy cluster needs a confirmation. If no controller can run `pcs`, cluster nodes are
`SKIPPED (cluster status unknown)` and the others still run.

- `stonith-enabled` is read with `sudo pcs property config stonith-enabled` (fallback `pcs config`);
  no `stonith-enabled` line means *unset* (Pacemaker default: true).
- `false` already: fencing is **not touched and never turned on by the script**; a prominent
  warning says so (with Instance HA, VMs of a failed compute are not evacuated while fencing is
  off) and shows `sudo pcs property set stonith-enabled=true` in case it is not intentional.
- `true` / unset: after the impact is shown and you type `yes`, a state file is written, then
  `sudo pcs property set stonith-enabled=false` is run and verified. If it is not `false`, no
  sosreport runs on cluster nodes.
- **Impact on Instance HA**: while fencing is disabled, a failed compute is not fenced and its VMs
  are **not evacuated** automatically. To keep that window short, cluster members are collected
  first and fencing is restored **right after their sosreports finish** — before the copies and
  before the non-cluster nodes and the undercloud.

**Restore and state file** — fencing is restored to its **original** value (`true` →
`set stonith-enabled=true`; unset → `pcs property unset stonith-enabled`, fallback `set true`),
verified, then the state file is deleted. The restore also runs on error, `Ctrl-C`, `SIGTERM`, and
`SIGHUP` (a second `Ctrl-C` does not cut it short); if a controller fails, the next one is tried. If
all fail, a large warning with the manual command is shown, the state file is kept, and the exit
code is 2. The state file `log/rhosp/collect-sosreport-fencing.state` (run id, controller, original
value, time) covers what a trap cannot (`kill -9`, power loss): the next run shows a prominent warning
and offers `r` (restore now to the recorded value), `s` (continue; if this run disables fencing, the
recorded value is restored at the end), or `q` (quit). If fencing is already back on, the state
file is removed. A lock (`log/rhosp/collect-sosreport.lock`) prevents two runs from changing fencing
at the same time; run it inside `tmux`/`screen`.

**Results** — sosreport writes `/var/tmp/sosreport-<hostname>-<case-id>-<YYYY>-<MM>-<DD>-<random>.tar.xz`
(owned by root) plus `<archive>.sha256`. The location is parsed from the sosreport output (fallback:
the newest `/var/tmp/sosreport-*.tar.xz` newer than the node's pre-check time). On the node the archive and its
`.sha256` are `chown`ed to the SSH user, copied with `scp` to `--dest` with permission `600` (a name
that already exists is never overwritten: the copy gets a `-<run_id>` suffix), and the SHA-256 is
verified (`FAILED (checksum mismatch)` keeps the file on the node). Afterwards one question offers to
delete the copied files from the nodes (`rm` without `sudo`). **`/tmp` is the default destination:
its content can be removed automatically (systemd-tmpfiles) and is lost on reboot when it is a
tmpfs — move the archives to a safe place**, or use `--dest`. The archives contain configuration and
sensitive data.

Report: `log/rhosp/collect-sosreport-<run_id>-results.tsv` (`600`) with timestamp, hostname, role,
ip, rhosp_release, result, remote_file, local_file, size_bytes, sha256, duration_s, message. The log
has `RESULT action=disable-fencing` / `action=enable-fencing` (resource = cluster name) and
`action=sos-report` per node.

Environment (mainly for tests): `OSOPS_SSH`, `OSOPS_SCP`, `OSOPS_ANSIBLE_INVENTORY`, `OSOPS_FZF`,
`OSOPS_RHOSP_RELEASE_FILE`, `OSOPS_STACK_HOME`, `OSOPS_SOS_LOCAL_DIR`, `OSOPS_SOS_MIN_FREE_GB` (5),
`OSOPS_SOS_MIN_FREE_HARD_GB` (1), `OSOPS_SOS_DEST_GB_PER_NODE` (2), `OSOPS_SOS_PROGRESS_INTERVAL` (10).

### Backup Network State (`rhosp/backup-network-state.sh`)

Backs up the network state of selected **RHOSP 17.1** nodes to the undercloud: routing
(`ip -4/-6 route show table all`, `ip -4/-6 rule show`, plus `ip -j` JSON when supported),
`iptables-save` / `ip6tables-save` (the backend, `nf_tables` or `legacy`, is recorded from
`iptables --version`) and `nft list ruleset` (all families). Modifies resources: **no** — nothing is
ever applied, flushed, restored or added on a node. Run it on the undercloud as user `stack`; nodes
are reached with the inventory user over SSH (same inventory search, picker and host key handling as
the other RHOSP scripts). Marked `@platform: rhosp`.

```bash
# From the TUI: no arguments — nodes are picked (entries "[semua node]" = --all, "[semua <Role>]",
# "Undercloud (lokal)")
rhosp/backup-network-state.sh

# Directly / from cron (no terminal: --nodes/--node/--role or --local is required)
rhosp/backup-network-state.sh --nodes overcloud-controller-0,overcloud-computeiha-0
rhosp/backup-network-state.sh --role Controller --include-netns
rhosp/backup-network-state.sh --all --parallel 8              # all overcloud nodes + undercloud; asks to type the node count
rhosp/backup-network-state.sh --role ComputeInstanceHA --counters --output-dir /srv/backup/netstate
```

| Option | Description |
|---|---|
| `--nodes H1,H2`, `--node HOST`, `--role ROLE` | Target nodes (repeatable, case-insensitive) |
| `--all` | All overcloud nodes **and the undercloud** (like `--local`). The list is shown first (undercloud on a separate line), then the node count must be typed; needs a terminal. The picker entry `[semua node]` (top of the list) does the same |
| `--local` | Also back up the host running the script (undercloud) |
| `--include-netns` | Also back up every namespace from `ip netns list` (route, rule, iptables, nftables, e.g. `ovnmeta-*`, `qrouter-*`). More than 50 namespaces on a node asks for confirmation (no terminal: namespaces of that node are skipped). Names that are not `[A-Za-z0-9][A-Za-z0-9._:@-]*` are skipped, never used as a path |
| `--counters` | Keep counters (`iptables-save -c`, `nft list ruleset`). Default: no rule counters, chain policy counters set to `[0:0]`, `nft -s` — backups of unchanged rules are identical and diffable |
| `--no-verify` | Skip the syntax verification on the node (see below). The sha256 comparison node ↔ undercloud always runs |
| `--parallel N` | Nodes at the same time (default 4) |
| `--timeout SEC` | Collection time limit per node (default 120); a failed or timed-out node does not stop the others |
| `--output-dir DIR` | Parent directory (default `${OSOPS_BACKUP_DIR:-$HOME/osops-backups}/network-state`, not `/tmp`: backups must survive a reboot). Existing content is never touched |

How it works: one static script runs per node over SSH stdin (no user input in the remote command;
`sudo` only for `iptables-save`, `ip6tables-save`, `nft`, `ip -n`/`ip netns exec` and the verification).
Results are collected in a `mktemp` directory `/tmp/osops-netstate-<run_id>.*` (umask 077), sent
as a tar.gz over SSH stdout and removed by the remote script. When a node fails, times out or the
run is interrupted, the script additionally removes only that run's directories owned by the SSH
user directly under `/tmp` (`find /tmp -maxdepth 1 -type d -user "$(id -un)" -name
'osops-netstate-<run_id>.*'`). Tools missing on a node (e.g. `nft`, `ip6tables-save`) are `SKIPPED`
items with a reason, not a node error. **The snapshot is not atomic**: neutron/OVN agents can change
rules between commands; every command has its own timestamp in `meta.json`.

Result (directories `700`, files `600`, never overwritten, old backups never deleted):

```
<output-dir>/<run_id>/
├── MANIFEST.tsv     # host, item, status (OK/SKIPPED/FAILED), reason, size, sha256
├── SHA256SUMS
└── <host>/
    ├── routes-v4.txt  routes-v6.txt  rules-v4.txt  rules-v6.txt
    ├── routes-v4.json routes-v6.json rules-v4.json rules-v6.json
    ├── iptables-v4.rules  iptables-v6.rules  nftables.ruleset
    ├── meta.json      # hostname, node time, kernel, tool versions, backend, per-command rc/time/stderr
    └── netns/<ns>/... # with --include-netns
```

Verification (default on): on the same node, `iptables-restore --test`, `ip6tables-restore --test`
and `nft -c -f` check the backed-up files. None of them applies anything (test mode aborts instead of
committing; `nft -c` lets the kernel validate and abort the batch) — checked with iptables 1.8.11
(nf_tables) and nftables 1.1.6 in an isolated namespace (`tests/backup-network-state`, test
`real_verify`). Limitation: on the nf_tables backend `--test` only checks syntax (unknown options,
missing `COMMIT`); a missing chain or target is not detected. A failed verification marks the node
`FAILED` (files are kept). A ruleset with `xt match` / `xt target` expressions (iptables-nft
compatibility) cannot be loaded by `nft -f`: its nft verification is `SKIPPED` and the summary lists
those nodes. Afterwards the sha256 of every file on the node is compared with the copy on the
undercloud.

Summary: per node `SUCCESS`/`FAILED`/`SKIPPED`, backend, files, size, verification and skipped
items with reasons, the backup path and total size. Exit code 1 when a node `FAILED` (unreachable,
auth, sudo, timeout, transfer, sha256 mismatch, verification); a changed host key, or an unknown key
that is not accepted, is `SKIPPED`. The log `log/rhosp/backup-network-state-YYYYMMDD.log` has only
counts, statuses, item names and paths — never rule or route content (nft error messages are reduced
to `line N: Error: ...`).

Restoring: the backup script never restores anything. Use **Restore Network State**
(`rhosp/restore-network-state.sh`, below): dry-run diff by default, one node, runtime only, always
with auto-rollback.

Environment (mainly for tests): `OSOPS_BACKUP_DIR`, `OSOPS_SSH`, `OSOPS_ANSIBLE_INVENTORY`, `OSOPS_FZF`,
`OSOPS_RHOSP_RELEASE_FILE`, `OSOPS_STACK_HOME`.

### Restore Network State (`rhosp/restore-network-state.sh`)

Restores the **runtime** iptables/ip6tables, nftables and (limited) routes/rules of **one** overcloud
node from a Backup Network State run. Modifies resources: **yes**. Default is a **dry-run** that only
shows the diff between the backup and the node now; nothing changes without `--apply`, and `--apply`
always runs with an automatic rollback on the node. Marked `@platform: rhosp`.

```bash
# Dry-run: diff only (pickers for backup run, host and items when run from the TUI)
rhosp/restore-network-state.sh --backup-dir ~/osops-backups/network-state/<run_id> \
    --host overcloud-controller-0 --items iptables-v4,routes-v4

# Apply (terminal required: type the hostname, then RESTORE; confirm again after the checks)
rhosp/restore-network-state.sh --backup-dir ... --host overcloud-controller-0 --items iptables-v4 --apply

# Unfinished restore of a node: check (read-only), then clean up once it is finished
rhosp/restore-network-state.sh --status --host overcloud-controller-0
rhosp/restore-network-state.sh --clear-state --host overcloud-controller-0
```

| Option | Description |
|---|---|
| `--backup-dir DIR`, `--host HOST` | Backup run (`<...>/network-state/<run_id>/`, also `*-pre-restore`) and host in it; pickers without them (the run picker shows the age) |
| `--items LIST` | Required (no "all"): `iptables-v4`, `iptables-v6`, `nftables`, `routes-v4`, `routes-v6`, `rules-v4`, `rules-v6`. `netns` is refused (managed by OVN/neutron agents) |
| `--apply` | Apply (default dry-run) |
| `--rollback-timeout SEC` | Rollback timer on the node, default 180, 120–900. No option to extend it |
| `--save-diff FILE` | Full diff to FILE (`600`, never overwritten); otherwise the diff is only shown on the terminal |
| `--status`, `--clear-state` | See "State" below |

**Validation before anything else**: `SHA256SUMS` and the sha256/size in `MANIFEST.tsv`, the file
structure, and permissions (directories `700`, files `600`, owned by the operator). The hostname in
`meta.json` must equal `hostname -f` on the node, and the iptables backend (`nf_tables`/`legacy`) must
be the same — no override. Items that are not `OK` in the manifest, or whose verification `FAILED`,
cannot be chosen. On `nf_tables`, `nftables` cannot be combined with `iptables-v4/v6`: the nftables
ruleset already contains the iptables-nft tables (the diff says so). On `legacy` the combination is
allowed (iptables first, then nft). `nftables` is refused when the backup or the current ruleset
contains `xt` expressions (use `iptables-v4/v6`; the current one would make the rollback impossible).

**How items are applied** (runtime only — `/etc/sysconfig/iptables*`, `/etc/nftables/*`, director
config and services are never touched; **a reboot or the next director run restores the director
configuration**):

| Item | Apply | Rollback |
|---|---|---|
| `iptables-v4/v6` | `iptables-restore` of the backup file (atomic per table; tables not in the backup are left alone). Checked first with `--test` | `iptables-restore` of the pre-restore copy. Tables created by the restore are deleted (`nft delete table`, nf_tables) or **only emptied** (legacy — listed in the summary) |
| `nftables` | One atomic batch `flush ruleset` + backup via `nft -f`, checked first with `nft -c -f` on the same batch | `flush ruleset` + pre-restore ruleset |
| `routes-*`, `rules-*` | **Add-missing only** (from the `ip -j` JSON): entries in the backup that are missing now are added. Never deletes; `proto kernel`, link-local, the default route and the `local` table are never touched. Extra entries, changed attributes and default route differences are only listed as "manual action" | Deletes exactly the entries that were added |

**Flow of `--apply`**: diff and counts → region/stack, node, role, items, backup age → cluster check for
Pacemaker members (all nodes Online via `pcs status nodes` on another Controller; `stonith-enabled`
shown, warning when false) → `sudo -n`, `systemd-run`, tools → `flock` per node, warning outside
tmux/screen → type the hostname, then `RESTORE` → **pre-restore snapshot** of the node to
`<backup-base>/<run_id>-pre-restore/` (same format as a backup; if it fails, nothing happens) → the
recomputed diff must equal the one shown → upload over SSH stdin to `/var/lib/osops-restore/<run_id>/`
(root, `700`/`600`; the directory must not exist; the archive list is checked first: static names,
files/directories only) → verification on the node (`iptables-restore --test`, `nft -c -f`, also for the
pre-restore copy) → **rollback timer** → apply → checks:

1. a **new** SSH connection (`ControlMaster=no`, `ControlPath=none`);
2. Pacemaker members: from another Controller, `pcs status nodes` 3× over ~20 s: the node stays Online
   and the Online set is unchanged;
3. rule/route counts after apply equal the expected counts (on mismatch the item and table with both
   counts are shown — a neutron/OVN agent changing rules in between also triggers the rollback).

When all checks pass and at least 45 s of the timer remain, type the hostname within the remaining time
to **keep** the change: the timer is stopped and the node copy deleted. Otherwise (check failed, no or
wrong answer, less than 45 s left, `Ctrl-C`, lost connection) the timer is **never** cancelled: the
rollback runs (triggered early when a check fails), is verified over a new connection, and reported.

Rollback unit: `systemd-run --unit=osops-restore-rb-<run_id> --on-active=<N>s
--timer-property=AccuracySec=1s --property=Type=oneshot --property=TimeoutStartSec=120 /bin/bash
/var/lib/osops-restore/<run_id>/agent.sh rollback` — a transient timer owned by PID 1, independent of
the SSH session (not kept across a reboot, which reloads the director configuration anyway). The
rollback first checks `sha256sum -c` of its files; on failure it changes nothing and writes
`rollback.result` = `FAILED` (integrity), shown as **CRITICAL** with the path of the pre-restore
snapshot for a manual restore. Known detail: after an iptables rollback on nf_tables, `iptables-save`
is identical to before, while `nft list ruleset` may list tables in another order and show empty
built-in chains (policy ACCEPT) that `iptables` had created lazily — functionally the same.

**State**: `log/rhosp/restore-network-state-<host>.state` (`600`: run id, items, phase, timer unit,
pre-restore path) is written before the upload and removed only after a confirmation or a verified
rollback. While it exists, `--apply` for that node is refused (dry-run still works). `--status` shows the
timer, the rollback service, applied items and `rollback.result` (read-only, verifying a finished
rollback). `--clear-state` removes the state file and the node directory only when nothing is pending
and the rollback (if any) is verified; it asks to type the hostname. States: `PENDING_ROLLBACK`,
`ROLLBACK_RUNNING`, `ROLLED_BACK`, `ROLLBACK_FAILED` (critical), `CONFIRMED`, `NOT_APPLIED`,
`APPLIED_NO_TIMER` (e.g. node rebooted).

Summary per item: `APPLIED`, `ROLLED_BACK`, `NOT_APPLIED` (with reason), `ROLLBACK_FAILED` (critical),
plus the manual-action list. Exit code 0 (applied, dry-run or nothing to do), 1 (rolled back), 2
(critical: rollback failed or not verified). The log has items, change counts, check results,
confirmation/rollback events and `log_result` per item (`SUCCESS`, `FAILED`, `DECLINED`, `ABORTED`) —
never rule or route content.

### View Container Logs (`rhosp/view-container-logs.sh`) and Search Container Logs (`rhosp/search-container-logs.sh`)

Read and search the OpenStack service logs of **RHOSP 17.1** nodes (`/var/log/containers`, one
subdirectory per service, including `httpd/` and `stdouts/`) on several nodes at once. Both are
**read-only** (Modifies resources: **No**): on the nodes only `sudo -n find`, `sudo -n tail`, and
(search) `sudo -n grep` / `sudo -n zgrep` are run. Run them **on the undercloud as user `stack`**;
inventory, node picker, host keys and SSH are the same as *Collect sosreport* (`lib/rhosp.sh`). A
different RHOSP version or a user other than `stack` is only a warning. Marked `@platform: rhosp`.

- **View** — the last N lines (`tail`) or live (`follow`).
- **Search** — a keyword (e.g. a request ID) in selected files or in all logs.

**Common flow**

1. **Nodes** — the same picker as *Collect sosreport* (fzf multi-select or numbered menu) with one
   entry per role at the top, built from the inventory: `[semua Controller]`,
   `[semua ComputeInstanceHA]`, ... You can also pick single nodes, or use `--node` / `--role`
   (repeatable; `--node` also accepts the `canonical_hostname`).
2. **File discovery and pre-check** — one SSH call per node (in parallel):
   `sudo -n find /var/log/containers -type f -printf '%s\t%T@\t%P\0'`. An unreachable node, a host
   key mismatch, failed authentication, or failed `sudo` skips that node with the reason shown; if
   every node fails, the script exits. Unknown host keys need one confirmation (`accept-new`); with
   no terminal they are skipped.
3. **File picker** — the active files of all selected nodes merged: path, `nodes having it/selected`
   (e.g. `3/3`), largest size, newest change time, sorted by path. Typing `nova api` narrows to
   `nova/nova-api.log`; the preview shows the last 30 lines from the first node that has the file.
   Without fzf: a numbered menu with a text filter (all words must match). Rotated files (`.1`,
   `-YYYYMMDD`, `.gz`, `.xz`, `.bz2`, `.zst`) are not listed; they belong to their parent file. File
   names with characters other than letters, digits, and `@ _ + . , = -` are skipped with a warning.
   A file that exists on only some nodes is reported, and the run continues on the nodes that have it.
   `--log PATH` (relative to `/var/log/containers`, repeatable) skips the picker.

```bash
# View: from the TUI no arguments (nodes, files, mode, lines are asked)
rhosp/view-container-logs.sh
rhosp/view-container-logs.sh --role Controller --log nova/nova-api.log --lines 500
rhosp/view-container-logs.sh --node overcloud-computeiha-0 --log nova/nova-compute.log --mode follow
rhosp/view-container-logs.sh --role Controller --log keystone/keystone.log --save

# Search: trace one request ID on all controllers in all logs
rhosp/search-container-logs.sh --role Controller --all-logs --keyword req-6f1c2b0e-...
# The same from the TUI: pick "[semua Controller]", type the request ID, pick "[semua file log]"
rhosp/search-container-logs.sh --role Controller --log nova/nova-api.log --log neutron/server.log \
    --keyword 'No valid host' --ignore-case --context 3 --include-rotated
```

**View options**

| Option | Description |
|---|---|
| `--mode tail\|follow` | Default: asked (no terminal: `tail`) |
| `--lines N` | Lines for `tail` (default 200). For `follow`: initial lines per file before going live (default 10) |
| `--save` | Save the tail result (see below). Not possible with `follow` |

- **tail** — one SSH per node (`sudo -n tail -v -n N -- <files>`), in parallel. Results grouped
  per node and file with a header (`══════ <host> │ <file> ══════`), shown through
  `${PAGER:-less -R}`. Afterwards there is a menu: `[m]ode`, `[f]ile`, `[n]ode`, `[s]impan`,
  `[q] kembali`. Use it to keep browsing without selecting everything again.
- **follow** — every selected file on every selected node at the same time, one SSH per node (not
  per file). Every line has the prefix `[<host> <file>]` in a colour per node, in one stream.
  `Ctrl-C` stops all connections and returns to the TUI. There is no time limit.
- **How the remote `tail` stops** — the remote command is
  `sudo -n tail -F -v -n N --pid=$$ -- <files> & cat >/dev/null`. The ssh stdin is a FIFO that the
  script holds open and never writes to. When `ssh` ends (`Ctrl-C`, kill, closed connection),
  `sshd` closes the stdin of the remote command. `cat` ends, the remote shell exits, and
  `tail --pid` stops within about one second. No TTY is used (`BatchMode`, no `-t`).
  **Limitation:** if the network drops abruptly (no TCP FIN/RST reaches the node), `sshd` only
  closes the session after its keepalive detects it (`ClientAliveInterval`, or TCP keepalive). The
  remote `tail` keeps running until then. It only reads, but you can check with
  `ssh <node> pgrep -af 'tail -F'`.

**Search options**

| Option | Description |
|---|---|
| `--keyword TEXT` | Keyword. Without it, it is asked (required, not empty, no newline) |
| `--regex` | Keyword as ERE (`grep -E`). Default: fixed string (`grep -F`), so `req-1.2` does not match `req-1x2` |
| `--ignore-case` | Interactive: asked (default no) |
| `--all-logs` | All active files in `/var/log/containers`, no file picker. Same as the picker entry `[semua file log]`. The total size per node is shown first; the picker entry also asks for confirmation |
| `--include-rotated` | Also search rotated files: uncompressed ones (`grep`) and `.gz` (`zgrep`). `.xz`, `.bz2`, `.zst` are skipped and listed in the summary. Interactive: asked, with the number and total size of the rotated files (default no). Right after a rotation the active file can be empty (0 bytes) and the recent lines are in `.1` (seen on RHOSP 17.1.13, where rotation is `.N` / `.N.gz` up to about 14 files): use this option when a recent request is not found |
| `--context N` | Lines before and after a match (default 0) |
| `--max-per-file N` | Maximum matches per file per node (default 500, `grep --max-count`). A file that reaches it is marked `TERPOTONG` |
| `--timeout SEC` | Time limit per node (default 300) |
| `--save` | Save the result (see below) |

- **Remote command** — one SSH per node, all nodes in parallel. It runs as
  `nice -n 19 ionice -c3 timeout <SEC> sh -c '... xargs -0 sudo -n timeout -k 5 <SEC> grep|zgrep -H -n -F|-E [-i] --max-count=N [--context=N] -e "$1" --'`.
  The second `timeout` runs through `sudo` because `grep`/`zgrep` run as root, and the SSH user
  cannot signal them (sudo does not relay signals from its own process group). Without it, a
  timed-out search kept reading on the node (seen on RHOSP 17.1.13). Worst case per node is
  about 2 × `--timeout`. A node that timed out keeps its partial matches, and the total is
  marked `SEBAGIAN`.
  **The keyword and the file list are never part of the command string.** They are sent on the
  ssh stdin: line 1 is the keyword, lines 2–3 are the plain and `.gz` file lists. `xargs -0`
  splits long lists (e.g. `--all-logs`) to stay below the argument length limit. `-e` keeps a
  keyword that starts with `-` from being read as an option. Quotes, spaces, `$()`, `;` and
  backticks are matched literally.
- **Progress per node** — searching, done (number of matches), timeout, or failed. The result goes
  through the pager:
  - Every line has the prefix `[<host> <file>:<line>]`. Context lines use `[<host> <file>-<line>]`,
    and a `--` line separates context blocks.
  - Lines are grouped per node, then per file.
  - The keyword is highlighted (on a terminal only).
- **Summary** — shown at the top of the pager and printed again afterwards:
  - matches per node and per file, with `TERPOTONG`;
  - nodes that timed out (partial results are kept) or failed, with the reason;
  - compressed files that were skipped;
  - when nothing matched, a clear `TIDAK ADA KECOCOKAN ...` line with the searched scope.
- **Menu** — `[k]ata kunci baru` (same nodes and scope), `[c]akupan`, `[n]ode`, `[s]impan`,
  `[q] kembali`.

**Saving** (`--save` or `[s]` in the menu): the plain-text result (no colours) is written to
`/tmp/container-logs-<view|search>-<YYYYmmdd-HHMMSS>.log` with permission `600` and `noclobber`
(an existing name gets `-2`, `-3`, ...). Logs can contain sensitive data: delete the file when
done. `/tmp` can be cleaned by systemd-tmpfiles.

**Without a terminal**, colours and the pager are off, the result is printed, and there is no menu.
`--node`/`--role` plus `--log` (view), or plus `--keyword` and `--log`/`--all-logs` (search), are
required.

**Logging** (`log/rhosp/view-container-logs-*.log`, `search-container-logs-*.log`) — `INPUT`,
`SELECT`, `DISCOVERY` per node, `FILES` / `SCOPE`, `KEYWORD`, the mode, `RESULT action=lookup` per
node (`files=`, `matches=`, `truncated=`, `duration=`, `status=TIMEOUT|GAGAL`), `SAVE`, `SUMMARY`.
The content of the logs that were read is never written to the toolkit log. The fzf preview
(`--_preview`, internal) does not log.

Environment (mainly for tests): `OSOPS_SSH`, `OSOPS_ANSIBLE_INVENTORY`, `OSOPS_FZF`,
`OSOPS_RHOSP_RELEASE_FILE`, `OSOPS_STACK_HOME`, `OSOPS_CL_SAVE_DIR` (`/tmp`), `PAGER` (`less -R`).

## Logging

Every script run is logged, whether it is started from the TUI or directly
(`bash servers/get-instance-info.sh`).

```
/opt/openstack-ops-toolkit/log/
├── toolkit.log                                   # launcher: sessions, runs, context switches
├── identity/assign-user-to-project-20261010.log  # one file per script per day (append)
├── network/get-ip-info-20261010.log
├── servers/...
└── volumes/...
```

The subdirectory is the script's category (first directory of its path); a new category gets its
own subdirectory automatically. Scripts outside the toolkit (custom `scripts.env` entries) log to
`log/custom/`.

Line format — one event per line (newlines are escaped as `\n`):

```
<ISO 8601 time+TZ> <LEVEL> run=<run_id> user=<operator> <EVENT> key=value ...
```

```
2026-10-10T15:29:06+07:00 INFO run=20261010T152906-303852-369a user=syawal START script=identity/assign-user-to-project.sh pid=303945 os_user=opsadmin os_project=admin os_region=RegionOne os_auth_host=keystone.example.com:5000
2026-10-10T15:29:06+07:00 INFO run=20261010T152906-303852-369a user=syawal INPUT user=user9 project=demo role=admin
2026-10-10T15:29:06+07:00 INFO run=20261010T152906-303852-369a user=syawal CMD openstack role add --user user9 --project demo admin
2026-10-10T15:29:06+07:00 INFO run=20261010T152906-303852-369a user=syawal RESULT resource=user9 project=demo role=admin action=assign-role result=SUCCESS
2026-10-10T15:29:06+07:00 INFO run=20261010T152906-303852-369a user=syawal END rc=0 duration=0s
```

- `user` is the real Linux user (`SUDO_USER` when run through `sudo`).
- `START` records the OpenStack context: `OS_USERNAME`, `OS_PROJECT_NAME`, `OS_REGION_NAME`, and
  the host of `OS_AUTH_URL`. Passwords, tokens, and application credential secrets are never
  logged; the value of any environment variable whose name contains `PASSWORD`, `SECRET`, or
  `TOKEN` is replaced by `***` if it ever appears in a message.
- `RESULT` lines record the outcome per resource: `result` is one of `SUCCESS`, `FAILED`,
  `SKIPPED`, `DECLINED` (the operator answered "no"), or `ABORTED`.
- `END` records the exit code and duration (`signal=INT` when stopped with `Ctrl-C`).
- Script output is not copied to the log; scripts log their inputs, commands, and results.

Each run has a unique `run_id`. When started from the TUI, the same `run_id` is used in
`toolkit.log` and in the script log, so one grep shows the whole run:

```bash
grep -r 'run=20261010T152906-303852-369a' /opt/openstack-ops-toolkit/log
grep -rh 'result=FAILED' /opt/openstack-ops-toolkit/log/volumes/
```

Location:

| Setting | Effect |
|---|---|
| default | `<workdir>/log` (`/opt/openstack-ops-toolkit/log`; `./log` with `--workdir .`, ignored by git) |
| `OSOPS_LOG_DIR=/path` | Use another log directory |
| fallback | If the log directory is not writable, one warning is shown and logs go to `${XDG_STATE_HOME:-$HOME/.local/state}/openstack-ops-toolkit/log`. If that fails too, logging is disabled. A logging failure never stops a script. |

Retention is not automated yet; old daily files can be removed with e.g.
`find /opt/openstack-ops-toolkit/log -name '*.log' -mtime +90 -delete`.

## Adding a script

Create a Bash script in a category directory with a metadata header **directly after the
shebang** — that's all. No registration in `scripts.env` is needed.

```bash
#!/bin/bash
# ============================================================
# @name:        List Orphan Ports
# @description: List ports that are not attached to any device
# @mutates:     no
# @requires:    admin
# @tags:        neutron, port, cleanup
# ============================================================

set -o errexit
set -o nounset
set -o pipefail

# Logging terpusat (lib/logging.sh)
# shellcheck source=../lib/logging.sh
if ! source "${OSOPS_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/lib/logging.sh" 2>/dev/null; then
    echo "❌ lib/logging.sh tidak ditemukan. Periksa instalasi toolkit (install.sh)."
    exit 1
fi
log_init

# ... script ...
```

Logging (required for every script, see [Logging](#logging)):

| Function | Use |
|---|---|
| `log_init` | Once, right after sourcing. Logs `START`/`END` (exit code, duration) automatically. |
| `log_event INPUT key=value ...` | User input (IDs, IPs, names, input file paths) — never secrets. |
| `log_info` / `log_warn` / `log_error` | Free-text messages. `log_warn`/`log_error` also print to stderr; add `-q` when the script already printed the message. |
| `log_run cmd args...` | Log and run an OpenStack command; its stderr is shown and kept in `$LOG_LAST_ERROR`. |
| `log_result resource=<id> action=<action> result=<RESULT> [key=value ...]` | Outcome per resource. Required in scripts that change resources, including `DECLINED` / `SKIPPED`. |

Do not set your own `EXIT`/`INT`/`TERM` trap (it replaces the logging trap); for cleanup on
`Ctrl-C`, set `LOG_INTERRUPT_HOOK=<function>` (called before the script exits); for cleanup that
must always run (e.g. temporary files), set `LOG_EXIT_HOOK=<function>` (called once on any exit).
Do not pipe the whole script output through `tee`. In a nested category (`network/floating-ip/x.sh`) use `../..`
in the source line.

| Tag | Required | Description |
|---|---|---|
| `@name` | **Yes** | Display name. Files without `@name` are treated as helpers and not listed. |
| `@description` | No | One line. Fallback: the first comment line of the header block. |
| `@mutates` | No | `yes` / `no` (default `no`). Use `yes` for any script that changes resources — the launcher then asks for confirmation. The script must still ask for its own confirmation. |
| `@requires` | No | Free text, e.g. `admin`, `admin, cinder`. |
| `@tags` | No | Comma-separated keywords, included in search. |
| `@platform` | No | Environment the script is made for. Supported: `rhosp` (met when `/etc/rhosp-release` exists). When not met, the script is still listed, marked `(<platform> only)` in the table and menu, the preview shows `Platform : <platform> — tidak terpenuhi`, and `Enter` shows a message instead of running it (`RUN_BLOCKED` in `toolkit.log`). An unknown value counts as not met (fail safe). It is only a marker — the script must check its environment itself. `--list` is not affected. To hide such a script on a host, use `!path` in `scripts.env`. |

Rules:

- Only the header block is parsed (comment lines after the shebang, until the first line of code).
- The category is the first directory of the path, so `network/floating-ip/release.sh` belongs to
  `network`. A new category is just a new directory.
- Files in `lib/`, `tests/`, and hidden directories are never listed (and never installed) — put
  shared helpers in `lib/` (e.g. `lib/logging.sh`) and test stubs/fixtures in `tests/`.
- Call the OpenStack CLI through a wrapper (`OS_CMD` array + `os_cli` function, overridable via
  `OSOPS_OS_CMD`) and parse JSON output (`-f json`) with `jq`.
- Read prompts from `/dev/tty`. When a loop over an input file asks questions, read the whole file
  first (`mapfile`) — never `while read ... < file`, or the prompts consume the file.
- The script inherits the OpenStack credentials (`OS_*` variables) loaded by the toolkit.
- A temporary change of cluster configuration (e.g. `stonith-enabled`) must record the original
  value, restore exactly that value (not an assumed one) through `LOG_EXIT_HOOK`, and keep a state
  file so a later run can restore it after a crash (see *Collect sosreport*).

Then:

1. Press `Ctrl-R` in the TUI (or run `bash main.sh --workdir . --list`) to check it is discovered.
2. Re-run `./install.sh` to deploy it.
3. Regenerate the table in [Operational scripts](#operational-scripts) with `--list`.

## Local override: `scripts.env` (optional)

`scripts.env` in the workdir is an optional, per-server override file (not tracked by git).
See `scripts.env.example`.

| Line | Effect |
|---|---|
| `Display Name,path` | If `path` is a discovered script: change its display name. Otherwise: add it as a custom entry (category `custom`), e.g. a script outside the repo. |
| `!path` | Hide the script. |
| `# comment` | Ignored (trailing comments too). |

```
IP Lookup,network/get-ip-info.sh                         # rename
!volumes/import-vol-from-netapp.sh                       # hide on this server
Site Backup Check,/usr/local/sbin/check-backup.sh        # custom script
```

Relative paths resolve against the workdir. Existing `scripts.env` files in the old format
(one `Name,path` line per script) keep working without duplicates.

## Project structure

```
.
├── main.sh                 # Entry point: k9s-style TUI script launcher (discovery, --list)
├── install.sh              # Installer with requirement checks
├── scripts.env.example     # Example of the optional local override file
├── CLAUDE.md               # Architecture and contribution guide
├── lib/                    # Shared helpers for scripts (logging.sh, api.sh, netinfo.sh, rhosp.sh, containerlogs.sh, netstate.sh), never listed in the TUI
├── log/                    # Logs, created at runtime / by install.sh (not tracked by git)
├── tests/                  # Test stubs, fixtures and runners (not listed, not installed)
├── identity/               # Identity (Keystone) scripts
├── images/                 # Image (Glance) scripts
├── network/                # Network (Neutron) scripts
├── rhosp/                  # Red Hat OpenStack Platform (director/undercloud) scripts
├── servers/                # Server (Nova) scripts
└── volumes/                # Block storage (Cinder) scripts
```

Category directories are discovered dynamically; add a directory to add a category.

Tests for `servers/live-migrate.sh`, `volumes/delete-volume.sh`, `volumes/migrate-volume.sh` (stub
`cinder` that, like the real client, exits 0 when the API rejects a migration), `images/upload-img.sh`,
`network/collect-public-fip.sh`, `servers/list-instances-by-host.sh`, `network/get-ip-info.sh` and
`servers/search-instance.sh` (its stub emulates Nova's `name` regex filter on MySQL and PostgreSQL) run
against a stub OpenStack CLI (and stub `qemu-img` / `curl`; no cloud needed; requires `tmux`, `jq`,
`flock`; `fzf` for the picker tests; the `get-ip-info` installer test uses `unshare -r`).
`rhosp/collect-sosreport.sh` runs against stub `ssh`/`scp`/`ansible-inventory`/`sudo`/`sosreport`/`pcs`/`fzf`
and an inventory fixture (needs `ssh-keygen`). `rhosp/view-container-logs.sh` and
`rhosp/search-container-logs.sh` run against a stub `ssh` that executes the real remote commands
(`find`, `tail`, `grep`, `zgrep`, `nice`, `ionice`, `timeout`, `xargs`) on a fake
`/var/log/containers` tree per host, plus stub `sudo`/`fzf`/`less` (needs `setsid`, `gzip`).
`rhosp/backup-network-state.sh` runs its real remote script through a stub `ssh` (detached remote,
`/tmp` mapped per host) with stub `sudo`/`ip`/`iptables*`/`nft`; the `real_verify` test also uses
real `iptables`/`nft` inside `unshare -rn` when available. `rhosp/restore-network-state.sh` runs against a
stateful fake node (live iptables/nft/route/rule state, transient `systemd-run` timers, `pcs`), with
backups made by the real backup script; some tests wait for the 120 s rollback timer (~15 min in total):

```bash
bash tests/live-migrate/run.sh            # all tests
bash tests/live-migrate/run.sh abort      # only tests whose name matches
bash tests/delete-volume/run.sh
bash tests/migrate-volume/run.sh
bash tests/upload-img/run.sh
bash tests/collect-public-fip/run.sh
bash tests/list-instances-by-host/run.sh
bash tests/get-ip-info/run.sh
bash tests/list-routers/run.sh
bash tests/search-instance/run.sh
bash tests/collect-sosreport/run.sh
bash tests/create-vm/run.sh
bash tests/view-container-logs/run.sh
bash tests/search-container-logs/run.sh
bash tests/backup-network-state/run.sh
bash tests/restore-network-state/run.sh
```

## Troubleshooting

| Problem | Solution |
|---|---|
| `fzf tidak ditemukan` | Install fzf ≥ 0.20.0, or use `--no-fzf` |
| `Gagal melakukan autentikasi OpenStack` | Check the RC file: run `source <rc> && openstack token issue` manually |
| `Tidak ada script ber-@name di workdir` | The workdir has no discoverable scripts: run `./install.sh`, or point `--workdir` to the toolkit directory |
| A new script is missing from the list | Check that `@name` is in the header block directly after the shebang (not after `set -o ...` or code), the file ends in `.sh`, and it is not in `lib/` or a hidden directory; then press `Ctrl-R` |
| A script appears under `custom` | It is added by `scripts.env` with a path that discovery did not find — check the path |
| DESCRIPTION shows `⚠️ script tidak ditemukan` | A `scripts.env` entry points to a file that does not exist |
| Installer reports redundant `scripts.env` entries | They are now discovered automatically; remove those lines (optional) |
| Installer reports `scripts.env` entries pointing to an old script path | The script was renamed (e.g. `network/get-float-ip-info.sh` → `network/get-ip-info.sh`); replace the line as suggested |
| `Direktori log tidak bisa ditulis: ... — log dialihkan ke ...` | Your user cannot write to `log/`. Add the user to the log group (`sudo usermod -aG <group> <user>`, then log in again) or re-run `./install.sh --log-group <group>`. Until then, logs are in the fallback directory shown. |
| `Live migration lain sedang berjalan` | Another `live-migrate.sh` run holds `log/servers/live-migrate.lock` (the holder is shown). Wait for it to finish |
| `Delete volume lain sedang berjalan` | Another `delete-volume.sh` run holds `log/volumes/delete-volume.lock` (the holder is shown). Wait for it to finish |
| `Migrate volume lain sedang berjalan` | Another `migrate-volume.sh` run holds `log/volumes/migrate-volume.lock` (the holder is shown). Wait for it to finish |
| `RC file hanya berisi OS_CLOUD` (migrate-volume) | `cinder` does not read `clouds.yaml`: source an RC file that exports `OS_AUTH_URL`, `OS_USERNAME`, ... |
| `Cloud hanya mendukung compute microversion ... (< 2.30)` | Live migration to a chosen host needs compute API ≥ 2.30 |
| `Sumber URL butuh import method web-download, tidak tersedia di region ...` | The active region's Glance does not offer `web-download`: download the file and use `--file` |
| `Upload ditolak karena ada lebih dari satu image bernama ...` | The OpenStack client refuses an upload when more than one visible image has that name: use another name, or rename/hide the old images (rotation) |
| `collect-sosreport lain sedang berjalan` | Another run holds `log/rhosp/collect-sosreport.lock` (the holder is shown). Wait for it — two runs could overwrite each other's fencing state |
| `FENCING MUNGKIN MASIH DI-DISABLE OLEH EKSEKUSI SEBELUMNYA` | A previous *Collect sosreport* run stopped before restoring `stonith-enabled` (state file `log/rhosp/collect-sosreport-fencing.state`). Choose `r` to restore the recorded value, or restore manually with the command shown |
| `FENCING BELUM DIPULIHKAN!` | No controller could restore `stonith-enabled`. Run the command shown on a controller and check with `sudo pcs property config stonith-enabled`; delete the state file afterwards (or let the next run detect it) |
| A script is shown as `(rhosp only)` | Its `@platform` is not met on this host (`/etc/rhosp-release` missing). Run the toolkit on the undercloud, or hide it with `!path` in `scripts.env` |
| Container logs: node `DILEWATI (sudo failed)` / `(host key unknown)` | The SSH user needs passwordless `sudo` on the node (`tripleo-admin` has it by default). Unknown host keys are only accepted after a confirmation on a terminal; without a terminal they are skipped |
| Container logs: `tail` still running on a node after a lost connection | Only possible when the network dropped abruptly: `sshd` closes the session after its keepalive. Check with `ssh tripleo-admin@<node> pgrep -af 'tail -F'` (it only reads; it stops at the next session close or can be ended with `sudo pkill -f 'tail -F -v'`) |
| `lib/logging.sh tidak ditemukan` | `lib/` is missing from the install: re-run `./install.sh` |
