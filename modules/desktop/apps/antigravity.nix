{ hey, lib, config, options, pkgs, ... }:

with lib;
with hey.lib;
let
  cfg = config.modules.desktop.apps.antigravity;
  hasNixLd = builtins.hasAttr "programs" options && builtins.hasAttr "nix-ld" options.programs;

  antigravityUpdate = pkgs.writeShellApplication {
    name = "antigravity-update";
    runtimeInputs = [ pkgs.python3 pkgs.coreutils ];
    text = ''
      exec python3 - "$@" <<'PY'
      import base64
      import hashlib
      import os
      import platform
      import re
      import shutil
      import stat
      import subprocess
      import sys
      import tempfile
      import urllib.request

      MANIFEST_BASE = "${cfg.manifestBaseUrl}".rstrip("/")

      def detect_arch() -> str:
          machine = platform.machine().lower()
          if machine in ("x86_64", "amd64"):
              return "x64"
          if machine in ("aarch64", "arm64"):
              return "arm64"
          raise RuntimeError(f"Unsupported architecture: {machine}")

      def parse_manifest(text: str):
          version_match = re.search(r"(?m)^version:\s*([^\s]+)\s*$", text)
          version = version_match.group(1) if version_match else "unknown"

          current_url = None
          for raw_line in text.splitlines():
              line = raw_line.strip()
              if line.startswith("- url:"):
                  current_url = line.split(":", 1)[1].strip().strip("'\"")
              elif line.startswith("url:") and current_url is None:
                  current_url = line.split(":", 1)[1].strip().strip("'\"")
              elif line.startswith("sha512:") and current_url and current_url.endswith(".AppImage"):
                  sha512 = line.split(":", 1)[1].strip().strip("'\"")
                  return version, current_url, sha512
          raise RuntimeError("Could not find an AppImage entry in upstream manifest.")

      def file_sha512_b64(path: str) -> str:
          h = hashlib.sha512()
          with open(path, "rb") as f:
              for chunk in iter(lambda: f.read(1024 * 1024), b""):
                  h.update(chunk)
          return base64.b64encode(h.digest()).decode("ascii")

      def extract_icon(appimage_path: str, icon_dest: str) -> None:
          os.makedirs(os.path.dirname(icon_dest), exist_ok=True)
          with tempfile.TemporaryDirectory(prefix="antigravity-icon-") as tmpdir:
              rel_icon = "usr/share/icons/hicolor/512x512/apps/antigravity.png"
              res = subprocess.run(
                  [appimage_path, "--appimage-extract", rel_icon],
                  cwd=tmpdir,
                  stdout=subprocess.DEVNULL,
                  stderr=subprocess.DEVNULL,
              )
              extracted = os.path.join(tmpdir, "squashfs-root", rel_icon)
              if res.returncode == 0 and os.path.isfile(extracted):
                  tmp_icon = f"{icon_dest}.tmp.{os.getpid()}"
                  shutil.copy2(extracted, tmp_icon)
                  os.replace(tmp_icon, icon_dest)

      def main() -> int:
          xdg_data_home = os.environ.get("XDG_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share")
          install_dir = os.path.join(xdg_data_home, "antigravity")
          appimage_path = os.path.join(install_dir, "Antigravity.AppImage")
          icon_path = os.path.join(xdg_data_home, "icons", "hicolor", "512x512", "apps", "antigravity.png")
          os.makedirs(install_dir, exist_ok=True)

          arch = detect_arch()
          manifest_url = f"{MANIFEST_BASE}/latest-{arch}-linux.yml"
          req = urllib.request.Request(manifest_url, headers={"User-Agent": "antigravity-bootstrap"})
          with urllib.request.urlopen(req, timeout=30) as resp:
              manifest_text = resp.read().decode("utf-8")

          version, url, expected_sha512 = parse_manifest(manifest_text)

          if os.path.isfile(appimage_path) and os.access(appimage_path, os.X_OK):
              if file_sha512_b64(appimage_path) == expected_sha512:
                  if not os.path.isfile(icon_path):
                      extract_icon(appimage_path, icon_path)
                  print(f"Antigravity {version} is already up to date ({appimage_path}).")
                  return 0

          print(f"Downloading Antigravity {version} from {url}...", file=sys.stderr)
          tmp_path = os.path.join(install_dir, f".Antigravity.AppImage.tmp.{os.getpid()}")
          h = hashlib.sha512()
          try:
              dl_req = urllib.request.Request(url, headers={"User-Agent": "antigravity-bootstrap"})
              with urllib.request.urlopen(dl_req, timeout=300) as resp, open(tmp_path, "wb") as out:
                  while True:
                      chunk = resp.read(1024 * 1024)
                      if not chunk:
                          break
                      out.write(chunk)
                      h.update(chunk)

              actual_sha512 = base64.b64encode(h.digest()).decode("ascii")
              if actual_sha512 != expected_sha512:
                  raise RuntimeError(
                      f"SHA-512 mismatch for {url}: expected {expected_sha512}, got {actual_sha512}"
                  )

              os.chmod(tmp_path, stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
              os.replace(tmp_path, appimage_path)
          except Exception:
              if os.path.exists(tmp_path):
                  os.unlink(tmp_path)
              raise

          extract_icon(appimage_path, icon_path)
          print(f"Installed Antigravity {version} to {appimage_path}.")
          return 0

      if __name__ == "__main__":
          sys.exit(main())
      PY
    '';
  };

  antigravityLauncher = pkgs.writeShellApplication {
    name = "antigravity";
    runtimeInputs = [ antigravityUpdate ];
    text = ''
      data_home="''${XDG_DATA_HOME:-$HOME/.local/share}"
      appimage="$data_home/antigravity/Antigravity.AppImage"

      if [ ! -x "$appimage" ]; then
        antigravity-update
      fi

      extra_args=()
      has_password_store=0
      has_ozone_platform=0
      for arg in "$@"; do
        case "$arg" in
          --password-store|--password-store=*)
            has_password_store=1
            ;;
          --ozone-platform|--ozone-platform=*)
            has_ozone_platform=1
            ;;
        esac
      done

      if [ "$has_password_store" -eq 0 ]; then
        # Hyprland is not reliably detected by Electron's password-store fallback.
        extra_args+=("--password-store=gnome-libsecret")
      fi

      if [ -n "''${WAYLAND_DISPLAY:-}" ] && [ "$has_ozone_platform" -eq 0 ]; then
        extra_args+=("--enable-wayland-ime" "--wayland-text-input-version=3")
      fi

      ${concatMapStringsSep "\n" (arg: "extra_args+=(${escapeShellArg arg})") cfg.extraArgs}

      ${if cfg.execPrefix == [] then ''
        exec "$appimage" "''${extra_args[@]}" "$@"
      '' else ''
        exec ${concatMapStringsSep " " escapeShellArg cfg.execPrefix} "$appimage" "''${extra_args[@]}" "$@"
      ''}
    '';
  };

  antigravityDesktop = pkgs.makeDesktopItem {
    name = "antigravity";
    desktopName = "Antigravity";
    comment = "Antigravity - Agentic Desktop Application";
    exec = "antigravity %U";
    icon = "antigravity";
    startupWMClass = "Antigravity";
    categories = [ "Development" ];
    mimeTypes = [ "x-scheme-handler/antigravity" ];
  };

  antigravityPackage = pkgs.symlinkJoin {
    name = "antigravity-app-launcher";
    paths = [
      antigravityLauncher
      antigravityUpdate
      antigravityDesktop
    ];
  };
in {
  options.modules.desktop.apps.antigravity = with types; {
    enable = mkBoolOpt false;
    manifestBaseUrl = mkOpt str "https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/manifest";
    extraArgs = mkOpt (listOf str) [];
    execPrefix = mkOpt (listOf str) [];
  };

  config = mkIf cfg.enable (mkMerge [
    {
      # Keep only the version-agnostic runtime and launcher in dotfiles;
      # ~/.local/share/antigravity/Antigravity.AppImage self-updates in place
      # via Electron's built-in AppImageUpdater.
      user.packages = [ antigravityPackage ];

      xdg.mime.defaultApplications = {
        "x-scheme-handler/antigravity" = "antigravity.desktop";
      };
    }

    (optionalAttrs hasNixLd {
      programs.nix-ld.enable = true;
      programs.nix-ld.libraries = with pkgs; [
        (lib.getLib fuse)
        alsa-lib
        at-spi2-atk
        at-spi2-core
        atk
        cairo
        cups
        dbus
        expat
        fontconfig
        freetype
        gdk-pixbuf
        glib
        gobject-introspection
        gtk3
        libGL
        libappindicator-gtk3
        libdbusmenu-gtk3
        libdrm
        libgbm
        libnotify
        libpulseaudio
        libsecret
        libx11
        libxcb
        libxcomposite
        libxcursor
        libxdamage
        libxext
        libxfixes
        libxi
        libxkbcommon
        libxrandr
        libxscrnsaver
        libxshmfence
        libxtst
        mesa
        nspr
        nss
        pango
        pciutils
        pipewire
        stdenv.cc.cc.lib
        systemd
        vulkan-loader
        wayland
        zlib
      ];
    })
  ]);
}
