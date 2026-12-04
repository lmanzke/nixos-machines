# The first machine: nothing but the base system.
{ ... }:
{
  imports = [ ./disko.nix ];

  system.stateVersion = "26.11";
}
