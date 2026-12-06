# PIA VPN profiles for GNOME's network menu, declared here instead of clicked
# together. The username and password come from groups/personal.yaml in
# nix-secrets; sops renders them into a root-only env file that
# NetworkManager substitutes into the profile at boot/switch. The CA is PIA's
# public certificate (same one for every PIA region).
{
  config,
  inputs,
  ...
}: let
  personal = "${inputs.nix-secrets}/groups/personal.yaml";
  pia = {
    id,
    uuid,
    remote,
  }: {
    connection = {
      inherit id uuid;
      type = "vpn";
      autoconnect = false;
    };
    vpn = {
      service-type = "org.freedesktop.NetworkManager.openvpn";
      connection-type = "password";
      username = "$PIA_USERNAME";
      password-flags = "0";
      inherit remote;
      ca = "${./vpn/pia-ca.pem}";
      auth = "sha1";
      cipher = "aes-128-cbc";
      compress = "yes";
      dev = "tun";
      remote-cert-tls = "server";
      reneg-seconds = "0";
    };
    vpn-secrets.password = "$PIA_PASSWORD";
    ipv4.method = "auto";
    ipv6.method = "auto";
  };
in {
  sops.secrets.pia-username.sopsFile = personal;
  sops.secrets.pia-password.sopsFile = personal;
  sops.templates."pia-vpn.env".content = ''
    PIA_USERNAME=${config.sops.placeholder.pia-username}
    PIA_PASSWORD=${config.sops.placeholder.pia-password}
  '';

  networking.networkmanager.ensureProfiles = {
    environmentFiles = [config.sops.templates."pia-vpn.env".path];
    profiles.pia-seattle = pia {
      id = "PIA Seattle";
      uuid = "c9b1fb39-bb9e-46e5-9e39-8c37c09bb47c";
      remote = "us-seattle.privacy.network:1198";
    };
  };
}
