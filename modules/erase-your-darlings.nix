# Erase your darlings (https://grahamc.com/blog/erase-your-darlings/): `/` is rolled back to
# an empty snapshot on every boot. What survives a reboot is /nix, /home, and what is listed
# under /persist below. Everything else a machine needs must come from its configuration.
#
#   eraseYourDarlings = {
#     enable = true;
#     disk = "/dev/sda";
#     directories = [ "/var/lib/postgresql" ];   # this machine's own state
#   };
#
# Differences from the 2020 article, which no longer works as written:
#   - The rollback is a systemd unit in the initrd. The article's
#     boot.initrd.postDeviceCommands belonged to the scripted initrd, which NixOS removed.
#   - Datasets carry their real mountpoints (mounted with `zfsutil`), not mountpoint=legacy.
#   - disko creates the pool and takes the @blank snapshot, instead of commands typed by hand.
#   - Kept paths are bind mounts made by the impermanence module, instead of hand-written
#     symlinks and tmpfiles rules.
{ config, lib, ... }:
let
  cfg = config.eraseYourDarlings;
  root = "rpool/local/root";
in
{
  options.eraseYourDarlings = {
    enable = lib.mkEnableOption "a root filesystem that is emptied on every boot";

    disk = lib.mkOption {
      type = lib.types.str;
      example = "/dev/sda";
      description = "The disk to install to. It is used whole.";
    };

    directories = lib.mkOption {
      type = lib.types.listOf lib.types.anything;
      default = [ ];
      example = [ "/var/lib/postgresql" ];
      description = "Directories to keep across reboots, in addition to the base set.";
    };

    files = lib.mkOption {
      type = lib.types.listOf lib.types.anything;
      default = [ ];
      description = "Files to keep across reboots, in addition to the base set.";
    };
  };

  config = lib.mkIf cfg.enable {
    # ZFS refuses to import a pool without a host id. Stable per machine, derived from its name.
    networking.hostId = lib.mkDefault (
      builtins.substring 0 8 (builtins.hashString "sha256" config.networking.hostName)
    );

    disko.devices = {
      disk.main = {
        type = "disk";
        device = cfg.disk;
        content = {
          type = "gpt";
          partitions = {
            # GRUB on SeaBIOS.
            bios = {
              size = "1M";
              type = "EF02";
            };
            # Kernels and GRUB's files, outside the pool so GRUB need not read ZFS.
            boot = {
              size = "1G";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/boot";
              };
            };
            zfs = {
              size = "100%";
              content = {
                type = "zfs";
                pool = "rpool";
              };
            };
          };
        };
      };

      zpool.rpool = {
        type = "zpool";
        options.ashift = "12";
        rootFsOptions = {
          mountpoint = "none";
          compression = "zstd";
          acltype = "posixacl";
          xattr = "sa";
          atime = "off";
        };
        # local/ can be rebuilt from this repository; safe/ is what a backup has to cover.
        datasets = {
          "local/root" = {
            type = "zfs_fs";
            mountpoint = "/";
            # Taken once, while the dataset is still empty: the state every boot returns to.
            postCreateHook = ''
              zfs list -t snapshot -H -o name ${root}@blank >/dev/null 2>&1 \
                || zfs snapshot ${root}@blank
            '';
          };
          "local/nix" = {
            type = "zfs_fs";
            mountpoint = "/nix";
          };
          "safe/home" = {
            type = "zfs_fs";
            mountpoint = "/home";
          };
          "safe/persist" = {
            type = "zfs_fs";
            mountpoint = "/persist";
          };
        };
      };
    };

    # The bind mounts below are set up early, so /persist has to be mounted in the initrd.
    fileSystems."/persist".neededForBoot = true;

    boot.initrd.systemd.services.erase-root = {
      description = "Roll / back to its empty snapshot";
      wantedBy = [ "initrd.target" ];
      after = [ "zfs-import-rpool.service" ];
      before = [ "sysroot.mount" ];
      path = [ config.boot.zfs.package ];
      unitConfig.DefaultDependencies = "no";
      serviceConfig.Type = "oneshot";
      script = "zfs rollback -r ${root}@blank";
    };

    environment.persistence."/persist" = {
      hideMounts = true;
      directories = [
        "/var/log"
        # The uid and gid NixOS gave each user and group; without it they can change.
        "/var/lib/nixos"
        # Timer stamps, the random seed, coredumps.
        "/var/lib/systemd"
      ]
      ++ cfg.directories;
      files = [ "/etc/machine-id" ] ++ cfg.files;
    };

    # Host keys are written straight to /persist. Generated on the first boot, they could not
    # be created through a bind mount of a file that does not exist yet.
    services.openssh.hostKeys = [
      {
        path = "/persist/etc/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
  };
}
