# What every machine shares: a Proxmox VM (SeaBIOS, virtio-scsi) whose address comes from the
# Proxmox cloud-init drive.
{ modulesPath, ... }:
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.initrd.availableKernelModules = [
    "ahci"
    "virtio_pci"
    "virtio_scsi"
    "sd_mod"
    "sr_mod"
  ];

  # GRUB for SeaBIOS. The disk it installs to comes from the machine's disko config (the
  # EF02 partition), so no device is named here.
  boot.loader.grub.enable = true;

  # The static address, gateway and DNS set on the VM in Proxmox (ipconfig0, nameserver).
  services.cloud-init = {
    enable = true;
    network.enable = true;
    # NixOS generates the SSH host keys (sshd-keygen). Left on, cloud-init generates them in
    # the same second on the first boot, and whichever comes second fails.
    settings = {
      ssh_deletekeys = false;
      ssh_genkeytypes = [ ];
    };
  };
  networking.useNetworkd = true;
  networking.useDHCP = false;

  services.qemuGuest.enable = true;

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
    };
  };

  users.users.admin = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = import ../ssh-keys.nix;
  };
  security.sudo.wheelNeedsPassword = false;

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
}
