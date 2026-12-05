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
| `installer/`           | The installer ISO and the key it clones this repository with         |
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
   this repository with `installer/deploy-key`, partitions the disk with the machine's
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

## The key in `installer/`

`installer/deploy-key` is a private key, committed on purpose. It is registered on this
repository as a read-only deploy key and has no other access. The installer needs it inside
the image because it clones before anything else exists. Anyone with the ISO or this
repository can read this repository, and nothing more.

To start your own copy: generate a new key pair there, register the public half as a
read-only deploy key on your repository, set `defaultRepo` in `installer/default.nix`, and
put your own public keys in `ssh-keys.nix`.
