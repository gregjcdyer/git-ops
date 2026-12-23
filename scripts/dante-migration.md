# Moving Dante from Snap Docker to Docker CE

This is a one-host maintenance script for Dante's nine running Compose projects.
It leaves the two remote VMs and Git alone. It skips the stopped nginx demo
because UniFi uses port 8080. It does not diagnose the SSH context failure.

## Before downtime

Keep an independent, tested backup of the VM and make sure you have console
access. Pause Git changes, image updates and other writers for the maintenance
window. Verify that Docker CE's default networking and published ports are
appropriate on this host. Snap daemon settings, custom firewall rules and
container writable layers are not migrated. Review any local Compose edits
and files outside the project directories, including symlink targets.

Copy only the script to Dante, then run it there. The default is preflight.

```sh
scp scripts/dante-migrate.sh serveradmin@192.168.0.64:~/
ssh serveradmin@192.168.0.64
sudo bash ~/dante-migrate.sh preflight
```

Preflight requires Ubuntu Jammy, Noble or Resolute, Python 3, curl, sudo,
GNU tar and a working Snap Docker CLI for serveradmin. It checks the reported
inventory, Compose files, mounts, network, daemon paths and estimated space.
It does not install packages or stop services. Allow extra room for changing
data, filesystem overhead, and separate partitions. Review any mismatch
before proceeding. Treat output and all backup files as sensitive.

## Cutover

Only during scheduled downtime, on Dante, run

```sh
sudo bash ~/dante-migrate.sh migrate
```

The script stages packages from Docker's Ubuntu APT repository and saves
running image IDs before stopping workloads. It stops Doco-CD first, archives
the nine home directories and MongoDB config volume while offline, checks
that tar can list the archives, then disables Snap Docker. It installs CE,
recreates proxy and the MongoDB config volume, and creates containers from
local image tags with pulls disabled. It compares images, environment,
commands, users, working directories and selected host settings before
starting projects. Doco-CD starts last and can resume Git reconciliation.

The original home bind mounts stay live. The CE projects use root-only
rendered Compose snapshots in /var/backups/dante-docker. Keep this directory
in place. It contains credentials. The original Compose files are unchanged.
Before switching back to those files or adopting them in Git, carry over the
cAdvisor /var/lib/docker mount, the external dante-unifi-configdb volume at
/data/configdb and the intended image pins. Preserve the project names.
The local migration tags have no registry backing.

Check Traefik routes and certificates, UniFi devices, Homebridge accessories,
Portainer, Prometheus targets, Grafana history and Doco-CD polling. Health
checks alone cannot validate application data. After a fresh login check

```sh
/usr/bin/docker ps
sudo /usr/bin/docker logs --tail 50 doco-cd-doco-cd-1
/usr/bin/docker context ls
```

The CE CLI does not inherit Snap's per-user contexts. Recreate arr and gpu
if absent. Doco-CD still needs its own access to contexts and SSH credentials.
Leave Snap disabled while CE runs.

## Rollback

If preparation failed before state.json was written, Snap workloads have
not been stopped by the script. Review staged APT files and the backup
directory before retrying. Never delete the backup to bypass a check.

If state.json exists, inspect the phase and use the following during the
same window, before making further changes to the stacks.

```sh
sudo cat /var/backups/dante-docker/state.json
sudo bash ~/dante-migrate.sh rollback
```

Rollback stops CE workloads if started, disables CE units, re-enables Snap
and starts the original containers by ID. It leaves CE packages and repository
files installed. Use /snap/bin/docker explicitly afterwards. If a guard
fails, keep the two engines isolated and inspect the failed unit or container
before continuing. Do not start both daemons against the same bind mounts.

Rollback switches engines. Shared bind mounts retain writes made on CE.
The original Snap MongoDB config volume does not receive CE changes. For
point-in-time recovery, stop both engines and restore the independent VM
backup or reconcile home.tar and configdb.tar offline. Do not extract over
running databases.
