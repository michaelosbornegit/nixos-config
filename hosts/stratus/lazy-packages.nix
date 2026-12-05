{
  pkgs,
  beammp,
  # Launchers built before codex-desktop-linux was removed still pass
  # codexDesktopLinux; accept and ignore it so they keep working until rebuilt.
  ...
}: let
  inherit (pkgs.stdenv.hostPlatform) system;
  beammpApps = beammp.apps.${system};
  retroarchSnes = pkgs.retroarch.withCores (cores: [cores.snes9x]);
in {
  beammp = pkgs.writeShellScriptBin "beammp" ''
    exec ${beammpApps.beammp.program} "$@"
  '';

  beammp-doctor = pkgs.writeShellScriptBin "beammp-doctor" ''
    exec ${beammpApps.beammp-doctor.program} "$@"
  '';

  beammp-link = pkgs.writeShellScriptBin "beammp-link" ''
    exec ${beammpApps.beammp-link.program} "$@"
  '';

  beammp-proton = pkgs.writeShellScriptBin "beammp-proton" ''
    exec ${beammpApps.beammp-proton.program} "$@"
  '';

  ps2 = pkgs.writeShellScriptBin "ps2" ''
    exec ${pkgs.pcsx2}/bin/pcsx2-qt "$@"
  '';

  retroarch = pkgs.writeShellScriptBin "retroarch" ''
    exec ${retroarchSnes}/bin/retroarch "$@"
  '';

  snes = pkgs.writeShellScriptBin "snes" ''
    exec ${retroarchSnes}/bin/retroarch "$@"
  '';

  parsec = pkgs.writeShellScriptBin "parsec" ''
    exec ${pkgs.parsec-bin}/bin/parsecd "$@"
  '';

  gamecube = pkgs.writeShellScriptBin "gamecube" ''
    exec ${pkgs.dolphin-emu}/bin/dolphin-emu "$@"
  '';

  blender = pkgs.blender.override {cudaSupport = true;};

  obs = pkgs.wrapOBS {
    plugins = with pkgs.obs-studio-plugins; [
      wlrobs
      obs-pipewire-audio-capture
      obs-gstreamer
      obs-vkcapture
    ];
  };

  kdenlive = pkgs.writeShellScriptBin "kdenlive" ''
    exec env QT_QPA_PLATFORM=xcb QT_QPA_PLATFORMTHEME=gnome ${pkgs.kdePackages.kdenlive}/bin/kdenlive "$@"
  '';

  # NVIDIA's OpenGL driver leaves Bambu Studio's 3D view white (on Wayland and
  # X11 alike), so run its OpenGL through Mesa's Zink on NVIDIA's Vulkan driver
  # instead, which still renders on the GPU. LD_LIBRARY_PATH is dropped because
  # a launcher's leftover one (e.g. Claude's) reaches the browser through the Google
  # sign-in link and breaks it with an older libnss3.
  bambu-studio = pkgs.writeShellScriptBin "bambu-studio" ''
    exec env -u LD_LIBRARY_PATH \
      GDK_BACKEND=x11 \
      __GLX_VENDOR_LIBRARY_NAME=mesa \
      __EGL_VENDOR_LIBRARY_FILENAMES=/run/opengl-driver/share/glvnd/egl_vendor.d/50_mesa.json \
      MESA_LOADER_DRIVER_OVERRIDE=zink \
      VK_ICD_FILENAMES=/run/opengl-driver/share/vulkan/icd.d/nvidia_icd.json \
      ${pkgs.bambu-studio}/bin/bambu-studio "$@"
  '';

  minecraft = pkgs.writeShellScriptBin "minecraft" ''
    export PATH="${pkgs.lib.makeBinPath [pkgs.ffmpeg]}:$PATH"
    exec ${pkgs.prismlauncher}/bin/prismlauncher "$@"
  '';

  inherit
    (pkgs)
    bottles
    discord
    google-chrome
    plex-desktop
    prismlauncher
    runelite
    scrcpy
    vesktop
    xclicker
    ;
}
