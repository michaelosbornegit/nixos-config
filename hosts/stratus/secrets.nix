# stratus decrypts its secrets with its own SSH host key (converted to an age
# key). Which secrets it gets is decided by the modules that declare them,
# e.g. ../personal.nix.
{inputs, ...}: {
  imports = [inputs.sops-nix.nixosModules.sops];

  sops = {
    age.sshKeyPaths = ["/etc/ssh/ssh_host_ed25519_key"];
    # age only: don't also import the RSA host key as a GPG key.
    gnupg.sshKeyPaths = [];
  };
}
