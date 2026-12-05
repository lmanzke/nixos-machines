# The first machine: nothing but the base system, on a root that is emptied on every boot.
{ ... }:
{
  eraseYourDarlings = {
    enable = true;
    disk = "/dev/sda";
  };

  system.stateVersion = "26.11";
}
