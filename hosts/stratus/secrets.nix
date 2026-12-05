# stratus decrypts its secrets with its own SSH host key (converted to an age
# key); the file is hosts/stratus.yaml in the private nix-secrets repo.
{inputs, ...}: {
  imports = [inputs.sops-nix.nixosModules.sops];

  sops = {
    defaultSopsFile = "${inputs.nix-secrets}/hosts/stratus.yaml";
    age.sshKeyPaths = ["/etc/ssh/ssh_host_ed25519_key"];

    # Signs what stratus serves to other machines once a binary cache is set
    # up. Public half, for nix.settings.trusted-public-keys on those machines:
    # stratus-cache-1:ebIVXlZFsKtGoNOjvs4HClPn7MSXUSeseXn0Q4uRi1E=
    secrets.nix-cache-signing-key = {};
  };
}
