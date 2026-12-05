# The installer ISO. Attached to a new Proxmox VM as its second boot device, it installs the
# machine named after the VM and reboots into it.
#
#   nix build .#installer-iso
#
# How it knows what to install: Proxmox puts a cloud-init drive (a volume labelled `cidata`)
# into the VM and writes the VM's name into its user-data as `hostname`. That name is the
# flake output to install. The VM's vendor-data snippet can override where the flake comes from:
#
#   nixos_config_repo         repository to clone        (default: defaultRepo below)
#   nixos_config_branch       branch                     (default: main)
#   nixos_config_flake_dir    directory with flake.nix   (default: .)
#   nixos_install_deploy_key  private key for the clone  (default: none)
#   nixos_install_age_key     the machine's age key, for sops-nix (default: none)
#
# The default repository is public and cloned over HTTPS, so the image holds no key. For a
# private repository, give an SSH URL and a read-only deploy key on the cloud-init drive
# (scripts/create-vm.sh --repo ... --deploy-key ...). The key then lives on the Proxmox host
# and in that one VM, not in an image that gets copied around.
{
  config,
  pkgs,
  modulesPath,
  ...
}:
let
  defaultRepo = "https://github.com/lmanzke/nixos-machines.git";

  install = pkgs.writeShellApplication {
    name = "install-nixos";
    runtimeInputs = with pkgs; [
      disko
      git
      openssh
      yq-go
      util-linux
      nix
      nixos-install-tools
      systemd
      # zpool, to hand a ZFS pool over cleanly after the install.
      config.boot.zfs.package
    ];
    text = ''
      # disko's CLI evaluates its own cli.nix with <nixpkgs>, which a systemd unit has no
      # NIX_PATH for. This is the nixpkgs the image was built from, already in its store.
      export NIX_PATH="nixpkgs=${pkgs.path}"

      hostname="''${1:-}"
      source="argument"
      repo="${defaultRepo}"
      branch="main"
      flake_dir="."
      cidata_key=""
      age_key=""

      # --- Hostname and overrides from the Proxmox cloud-init drive ---
      if [ -z "$hostname" ] && [ -e /dev/disk/by-label/cidata ]; then
        cidata=$(mktemp -d)
        if mount -o ro /dev/disk/by-label/cidata "$cidata"; then
          field() {
            if [ -f "$cidata/$1" ]; then
              yq -r "$2 // \"\"" "$cidata/$1" 2>/dev/null || true
            fi
          }
          h=$(field user-data .hostname)
          if [ -z "$h" ]; then h=$(field vendor-data .hostname); fi
          r=$(field vendor-data .nixos_config_repo)
          b=$(field vendor-data .nixos_config_branch)
          d=$(field vendor-data .nixos_config_flake_dir)
          cidata_key=$(field vendor-data .nixos_install_deploy_key)
          a=$(field vendor-data .nixos_install_age_key)
          umount "$cidata"
          if [ -n "$h" ]; then
            hostname="$h"
            source="cidata"
            if [ -n "$r" ]; then repo="$r"; fi
            if [ -n "$b" ]; then branch="$b"; fi
            if [ -n "$d" ]; then flake_dir="$d"; fi
            age_key="$a"
          fi
        fi
        rmdir "$cidata" 2>/dev/null || true
      fi

      if [ -z "$hostname" ]; then
        echo "ERROR: no hostname. There is no cloud-init drive, or it names none."
        echo "Run by hand: install-nixos <hostname>"
        exit 1
      fi
      # The hostname becomes a flake attribute name.
      if ! [[ "$hostname" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
        echo "ERROR: refusing hostname '$hostname': not a plain host name."
        exit 1
      fi

      echo "=== Installing $hostname (hostname from $source) from $repo, branch $branch ==="

      # --- Clone ---
      if [ -n "$cidata_key" ]; then
        echo "Using the clone key from the cloud-init drive."
        install -m 700 -d /root/.ssh
        (umask 077; printf '%s\n' "$cidata_key" > /root/.ssh/deploy-key)
        export GIT_SSH_COMMAND="ssh -i /root/.ssh/deploy-key -o IdentitiesOnly=yes"
      fi
      rm -rf /tmp/machines
      git clone -b "$branch" "$repo" /tmp/machines
      cd "/tmp/machines/$flake_dir"

      # --- Unattended path only: never wipe a disk that holds something ---
      # The ISO stays attached as the second boot device, so a machine whose disk stops
      # booting ends up here again. It must not be reinstalled over.
      if [ "$source" = "cidata" ]; then
        disks=$(nix eval --raw ".#nixosConfigurations.\"$hostname\".config.disko.devices.disk" \
          --apply 'disks: builtins.concatStringsSep "\n" (map (d: d.device) (builtins.attrValues disks))')
        if [ -z "$disks" ]; then
          echo "ERROR: $hostname declares no disko disks; nothing to install onto."
          exit 1
        fi
        for disk in $disks; do
          if [ ! -b "$disk" ]; then
            echo "ERROR: $disk (from $hostname's disko config) is not a block device here."
            exit 1
          fi
          if [ -n "$(wipefs --noheadings "$disk")" ]; then
            echo "REFUSING to install: $disk already holds a partition table or filesystem."
            echo "This ISO booted because the disk did not. Nothing has been changed."
            echo "To reinstall on purpose: wipefs --all $disk && systemctl start nixos-auto-install"
            echo "(or: install-nixos $hostname, which does not check)."
            exit 1
          fi
        done
      fi

      # --- Partition, install, reboot ---
      disko --mode disko --flake ".#$hostname"
      nixos-install --flake ".#$hostname" --no-root-passwd

      # --- The machine's age key, where sops-nix looks for it ---
      # On a machine whose root is erased on every boot it has to be under /persist.
      if [ -n "$age_key" ]; then
        if mountpoint -q /mnt/persist; then
          key_dir=/mnt/persist/var/lib/sops-nix
        else
          key_dir=/mnt/var/lib/sops-nix
        fi
        install -m 700 -d "$key_dir"
        (umask 077; printf '%s\n' "$age_key" > "$key_dir/key.txt")
        echo "Wrote the age key to ''${key_dir#/mnt}/key.txt."
      fi

      # A ZFS pool still imported here would look "in use by another system" to the installed
      # machine, which then refuses to import it. Export it. Harmless when there is no pool.
      umount -R /mnt
      zpool export -a

      echo "=== Installed. Rebooting in 5 seconds. ==="
      sleep 5
      systemctl reboot
    '';
  };
in
{
  imports = [ (modulesPath + "/installer/cd-dvd/installation-cd-minimal.nix") ];

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # `install-nixos <hostname>` by hand, for a rescue or a deliberate reinstall.
  environment.systemPackages = [ install ];

  programs.ssh.knownHosts."github.com".publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

  systemd.services.nixos-auto-install = {
    description = "Install the machine named on the cloud-init drive";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
      ExecStart = "${install}/bin/install-nixos";
    };
  };

  # Root SSH into the live system, for watching or repairing an install.
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "yes";
      PasswordAuthentication = false;
    };
  };
  users.users.root.openssh.authorizedKeys.keys = import ../ssh-keys.nix;
}
