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
    # Hostnames are PIA's OpenVPN ones (*.privacy.network, port 1198 for
    # aes-128-cbc UDP), not the *.pvt.site names in its v6 server list.
    # UUIDs are fixed so a rebuild updates a profile instead of duplicating it.
    profiles = builtins.mapAttrs (_: pia) {
      pia-seattle = {
        id = "PIA Seattle";
        uuid = "c9b1fb39-bb9e-46e5-9e39-8c37c09bb47c";
        remote = "us-seattle.privacy.network:1198";
      };
      pia-california = {
        id = "PIA California";
        uuid = "484e3c8c-40ca-4376-a80c-e9c3ea997428";
        remote = "us-california.privacy.network:1198";
      };
      pia-idaho = {
        id = "PIA Idaho";
        uuid = "9ecc9b48-7813-4721-93a6-ccc30926c514";
        remote = "us-idaho-pf.privacy.network:1198";
      };
      pia-denver = {
        id = "PIA Denver";
        uuid = "05c0b45c-c3b9-46c2-9201-edb0b37e8354";
        remote = "us-denver.privacy.network:1198";
      };
      pia-texas = {
        id = "PIA Texas";
        uuid = "b868463e-a4ff-478a-8263-2d9163f74f2c";
        remote = "us-texas.privacy.network:1198";
      };
      pia-chicago = {
        id = "PIA Chicago";
        uuid = "ccaeb9bb-b947-4ce4-b8dc-382c357e9b79";
        remote = "us-chicago.privacy.network:1198";
      };
      pia-indiana = {
        id = "PIA Indiana";
        uuid = "f7d9dd44-1a7e-4f59-8623-725cfe762338";
        remote = "us-indiana-pf.privacy.network:1198";
      };
      pia-atlanta = {
        id = "PIA Atlanta";
        uuid = "d78508de-fbfc-4744-a6e1-46dad6de0e90";
        remote = "us-atlanta.privacy.network:1198";
      };
      pia-new-york = {
        id = "PIA New York";
        uuid = "0cfee7aa-c955-46ce-9309-81009c1e9881";
        remote = "us-newyorkcity.privacy.network:1198";
      };
    };
  };
}
