# nixos-machines

NixOS machines that install themselves on Proxmox. An experiment.

A new VM gets a blank disk and the installer ISO built from this repository. It boots the
ISO once, installs the machine named after the VM from this repository, and reboots into
it. There is no template to clone.

## Layout

| Path                   | What it is                                                           |
| ---------------------- | -------------------------------------------------------------------- |
| `flake.nix`            | One `nixosConfigurations` entry per machine, plus the installer      |
| `hosts/common.nix`     | What every machine shares (boot loader, cloud-init network, SSH)     |
| `hosts/<name>/`        | One machine: its disk layout (`disko.nix`) and anything of its own   |
| `modules/`             | `erase-your-darlings.nix`: a root that is emptied on every boot      |
| `installer/`           | The installer ISO                                                    |
| `ssh-keys.nix`         | Public keys that may log in (`admin` on machines, `root` on the ISO) |
| `scripts/create-vm.sh` | Creates the VM on a Proxmox host                                     |

## Use

Build the ISO:

```
nix build .#installer-iso
```

Create the VM, from your own computer. Its name picks the machine:

```
scripts/create-vm.sh --host root@<proxmox> \
  --name autoinstall-test --vmid 120 \
  --ip 192.168.1.50/24 --gateway 192.168.1.1 \
  --iso result/iso/*.iso
```

The script works on the Proxmox host over SSH: it uploads the ISO the first time (later runs
reuse it) and runs the `qm` commands there. Nothing is installed on the host. If you log in as
a user other than root, add `--sudo`. Extra ssh options go in `SSH_OPTS`, for example
`SSH_OPTS="-i ~/.ssh/proxmox"`.

`--dry-run` checks everything on the host and prints the commands without creating anything;
`--help` lists the options (VLAN tag, storage, sizes). The `local` storage must allow snippets.

The install takes a few minutes; the VM's console shows it. Afterwards:
`ssh admin@192.168.1.50`.

## How it works

1. The VM boots `scsi0` first, then the ISO. A blank disk is not bootable, so the ISO boots.
2. Proxmox writes the VM's name into the cloud-init drive. The installer reads it, clones
   this repository over HTTPS, partitions the disk with the machine's
   disko config, runs `nixos-install` and reboots.
3. From then on the disk boots. The ISO stays attached and is not reached.
4. The installed machine takes its address, gateway and DNS from the same cloud-init drive.

If an installed disk ever stops booting, the VM lands on the ISO again. The installer then
refuses: it never touches a disk that already holds a partition table or filesystem. To
reinstall on purpose, log in to the ISO (console, or `ssh root@...`) and run
`wipefs --all /dev/sda && systemctl start nixos-auto-install`.

## Add a machine

1. Copy `hosts/autoinstall-test` to `hosts/<name>` and edit it.
2. Add `<name> = mkMachine "<name>";` to `flake.nix`.
3. Push to `main`, then create a VM called `<name>`.

The ISO does not need rebuilding for a new machine; it clones `main` at install time.

## A root that forgets

`modules/erase-your-darlings.nix` follows
[Erase your darlings](https://grahamc.com/blog/erase-your-darlings/): `/` is a ZFS dataset
that is rolled back to an empty snapshot on every boot. A machine turns it on with:

```nix
eraseYourDarlings = {
  enable = true;
  disk = "/dev/sda";
  directories = [ "/var/lib/postgresql" ]; # this machine's own state
};
```

What survives a reboot:

| Dataset              | Mounted at | Holds                                                    |
| -------------------- | ---------- | -------------------------------------------------------- |
| `rpool/local/nix`    | `/nix`     | The system itself; can be rebuilt from this repository   |
| `rpool/safe/home`    | `/home`    | Home directories                                         |
| `rpool/safe/persist` | `/persist` | The SSH host key, logs, `/var/lib/nixos`, the machine id |

Anything else written to `/` is gone after the next reboot. A service that keeps state needs
its directory listed in `directories`, or it starts empty every time. To see what a reboot
would throw away: `sudo zfs diff rpool/local/root@blank`. Only `rpool/safe` needs a backup.

The module differs from the 2020 article where NixOS has moved on: the rollback is a systemd
unit in the initrd (the article's `postDeviceCommands` hook no longer exists), datasets carry
their real mountpoints instead of `mountpoint=legacy`, disko creates the pool and the empty
snapshot, and the kept paths are bind mounts made by the
[impermanence](https://github.com/nix-community/impermanence) module.

## Secrets

A machine that decrypts secrets with [sops-nix](https://github.com/Mic92/sops-nix) needs a
private key before its first boot. It is not in the image: an image is copied around and
would carry one key for every machine. Each machine gets its own, handed over when the VM
is created.

```
age-keygen -o web1.age        # prints the public key; add it to .sops.yaml, re-encrypt, push
scripts/create-vm.sh ... --name web1 --age-key web1.age
```

The installer writes it to `/persist/var/lib/sops-nix/key.txt`, readable by root only (to
`/var/lib/sops-nix/key.txt` on a machine without `/persist`). Point sops-nix at it:

```nix
sops.age.keyFile = "/persist/var/lib/sops-nix/key.txt";
```

On its way the key sits in two places: the VM's snippet file on the Proxmox host
(`/var/lib/vz/snippets/self-install-<name>.yml`, mode 0600) and the VM's cloud-init drive,
which root inside the VM can read. Once the machine is installed neither is needed. On the
Proxmox host:

```
qm set <vmid> --delete cicustom
rm /var/lib/vz/snippets/self-install-<name>.yml
```

Proxmox rewrites the cloud-init drive without the key the next time the VM is started. Keep
your own copy of the key file somewhere safe (a password manager), or delete it and generate
a new one if the machine is ever reinstalled.

## A private repository

This repository is public, so the installer clones it over HTTPS and the image holds no key.
For a private copy, register a read-only deploy key on the repository and pass its private
half when creating the VM:

```
scripts/create-vm.sh ... --repo git@github.com:you/machines.git --deploy-key ~/.ssh/machines-deploy
```

The key goes into the VM's cloud-init snippet on the Proxmox host, not into the image.

To start your own copy, also set `defaultRepo` in `installer/default.nix` and put your own
public keys in `ssh-keys.nix`.
