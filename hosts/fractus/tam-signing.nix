# Signs TAM.app with a fixed self-signed certificate so macOS keeps its
# Accessibility grant across rebuilds (ad hoc signatures change every build).
# The certificate and key (PEM, concatenated) are tam-signing-key in
# groups/personal.yaml; the tam module imports them into a throwaway keychain
# for each build. To rotate: make a new one (command in tam's macos/README.md),
# `sops set` it, and grant Accessibility once more.
{
  config,
  inputs,
  user,
  ...
}: {
  sops.secrets.tam-signing-key = {
    sopsFile = "${inputs.nix-secrets}/groups/personal.yaml";
    owner = user;
  };

  home-manager.users.${user}.services.tam-macos.signingKeyFile =
    config.sops.secrets.tam-signing-key.path;
}
