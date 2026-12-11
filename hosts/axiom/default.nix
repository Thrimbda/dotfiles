# Axiom -- C1's Ryzen 9950X + RTX 5090 workstation

{ ... }:

{
  system = "x86_64-linux";

  imports = [
    ../../config/wireguard/linux.nix
    ./modules/files.nix
    ./modules/acorn.nix
    ./modules/lol-replay.nix
    ./modules/qwen.nix
    ./modules/autossh.nix
    ./modules/memory-protection.nix
    ./modules/sunshine.nix
    ./modules/sunshine-relay.nix
    ./modules/caelestia.nix
    ./modules/cloudflare.nix
    ./modules/codex.nix
    ./modules/hyprland-hotplug-guard.nix
    ./modules/nvidia-driver.nix
    ./modules/workstation.nix
  ];

  # Keep the QWERTY and Colemak XKB groups supplied to XWayland by Hyprland.
  config.i18n.inputMethod.fcitx5.settings.addons.xcb.globalSection."Allow Overriding System XKB Settings" = "False";

  modules = {
    theme = {
      active = "autumnal";
      wallpapers."*" = {
        path = "/home/c1/the-great-sage.jpg";
      };
    };

    profiles = {
      role = "workstation";
      user = "c1";
      networks = [ "sh" ];
      hardware = [
        "cpu/amd"
        "gpu/nvidia"
        "audio"
        "audio/realtime"
        "ssd"
        "bluetooth"
        "wifi"
      ];
    };

    desktop = {
      caelestia.wallpaper.enable = true;
      hyprland = {
        enable = true;
        extraConfig = ''
          -- Wine's X11 driver builds its key bindings from the first XKB group.
          -- Keep Colemak active for text input and Hyprland shortcuts.
          hl.config({
            input = {
              kb_layout = "us,us",
              kb_variant = ",colemak",
              resolve_binds_by_sym = true,
            },
          })

          local function selectColemak()
            hl.exec_cmd("hyprctl switchxkblayout all 1")
          end

          hl.on("hyprland.start", selectColemak)
          hl.on("config.reloaded", selectColemak)

          hl.config({
            render = {
              -- Work around Hyprland 0.53.x color-management crashes on DPMS/resume.
              -- HDR is lower priority than 240Hz and needs color management, so keep
              -- this guard until the Axiom session is re-tested on the real display.
              cm_enabled = false,
            },
          })

          hl.config({
            misc = {
              -- Permit relaunching the Caelestia WlSessionLock client if it exits.
              allow_session_lock_restore = true,
              -- DPMS wake must be handled by the compositor while the lock surface owns input.
              key_press_enables_dpms = true,
              mouse_move_enables_dpms = true,
            },
          })

          hl.config({
            cursor = {
              -- XDPH cannot embed a hardware cursor in RustDesk's capture.
              no_hardware_cursors = true,
            },
          })
        '';
        monitors = [
          {
            output = "desc:Microstep MPG272UX OLED 0x01010101";
            modePolicy = "native-max-refresh";
            fallbackMode = "3840x2160@240";
            position = "0x0";
            scale = 1.5;
            primary = true;
            match = {
              make = "Microstep";
              model = "MPG272UX OLED";
              serial = "0x01010101";
            };
          }
          {
            output = "desc:Dell Inc. DELL U2720QM 42N2YG3";
            modePolicy = "native-max-refresh";
            fallbackMode = "3840x2160@60";
            position = "2560x0";
            scale = 1.5;
            match = {
              make = "Dell Inc.";
              model = "DELL U2720QM";
              serial = "42N2YG3";
            };
          }
        ];
        monitorHotplug = {
          enable = true;
          unknown = {
            enable = true;
            modePolicy = "native-max-refresh";
            position = "auto";
            scale = 1.5;
          };
        };
        hypridle.enable = false;
        workspaces.secondary.enable = true;
      };
      apps = {
        antigravity.enable = true;
        clash-verge.enable = true;
        discord.enable = true;
        sidra.enable = true;
        steam = {
          enable = true;
          dwproton.enable = true;
          dotaRelayRouting.enable = true;
        };
        thunar.enable = true;
      };
      input = {
        colemak.enable = true;
        fcitx5 = {
          enable = true;
          rime.enable = true;
          pinyin.enable = true;
        };
      };
      browsers.zen.enable = true;
      term = {
        default = "foot";
        foot.enable = true;
      };
      media.video.enable = true;
    };

    dev = {
      node.enable = true;
      deno.enable = true;
      playwright.enable = true;
      rust.enable = true;
      python.enable = true;
      java.enable = true;
    };
    editors = {
      default = "nvim";
      vim.enable = true;
      vscode.enable = true;
    };
    shell = {
      direnv.enable = true;
      git.enable = true;
      gnupg.enable = true;
      tmux.enable = true;
      zsh.enable = true;
    };
    services = {
      ssh.enable = true;
      docker.enable = true;
      calibre.enable = true;
      gnome-keyring.enable = true;
    };
    system.utils.enable = true;
  };

  hardware = { ... }:
    let
      home = "/home/c1";
      bindData = source: {
        device = "/data/${source}";
        fsType = "none";
        options = [ "bind" "nofail" ];
        depends = [ "/data" ];
      };
    in {
      boot.supportedFilesystems = [ "ntfs" ];

      fileSystems = {
        "/" = {
          device = "/dev/disk/by-label/nixos-2t";
          fsType = "ext4";
          options = [ "noatime" ];
        };

        "/boot" = {
          device = "/dev/disk/by-label/AXIOM2T";
          fsType = "vfat";
        };

        "/data" = {
          device = "/dev/disk/by-label/axiom-data";
          fsType = "ext4";
          options = [ "noatime" "nofail" "x-systemd.device-timeout=10s" ];
        };

        "${home}/.local/share/Steam" = bindData "games/Steam";
        "${home}/Games" = bindData "games/Games";
        "${home}/Game" = bindData "games/Game";
        "${home}/.local/share/models" = bindData "models/local-share";
        "${home}/Work/muse/comfyui/models" = bindData "models/muse-comfyui";
        "${home}/Work/muse/qwen/models" = bindData "models/muse-qwen";
        "${home}/Work/muse/models" = bindData "models/muse";
        "${home}/Work/muse/voice/models" = bindData "models/muse-voice";
        "${home}/.cache/huggingface" = bindData "cache/huggingface";
      };

      virtualisation.docker.daemon.settings."data-root" = "/data/docker";
      systemd.services.docker.unitConfig.RequiresMountsFor = [ "/data" ];

      # Disable the 16G NVMe swap partition (`swap-2t`): large disk swap turns
      # >46G multi-worker compute spikes into multi-minute swap thrashing
      # livelocks. Keep a small 8G zram swap for cold desktop pages instead, and
      # mask systemd-gpt-auto-generator so GPT swap auto-discovery does not
      # re-activate the partition on boot or daemon-reload.
      swapDevices = [ ];
      systemd.generators."systemd-gpt-auto-generator" = "/dev/null";
    };
}
