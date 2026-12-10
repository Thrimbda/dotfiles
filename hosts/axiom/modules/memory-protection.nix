{ config, lib, pkgs, ... }:

let
  uid = toString config.users.users.${config.user.name}.uid;

  accessServices = [
    "sshd"
    "autossh-reverse-ssh"
    "frpc"
    "NetworkManager"
    "systemd-resolved"
    "systemd-logind"
    "systemd-journald"
    "dbus-broker"
  ];

  # Soft memory ceiling + zram swap ceiling (no hard MemoryMax kill wall):
  # exceeding MemoryHigh pushes cold agent pages into fast zram while leaving
  # physical RAM protected for the desktop/game via MemoryLow; earlyoom handles
  # true system-wide exhaustion before swap thrashing can stall the UI.
  normalMemoryHigh = "28G";
  normalMemorySwapMax = "24G";
  normalCpuWeight = "20";
  normalIoWeight = "20";

  gamemodeMemoryHigh = "20G";
  gamemodeCpuQuota = "1600%";
  gamemodeCpuWeight = "1";
  gamemodeIoWeight = "1";

  agentRun = pkgs.writeShellScriptBin "agent-run" ''
    set -euo pipefail

    if [ "$#" -eq 0 ]; then
      echo "Usage: agent-run <command> [args...]" >&2
      exit 2
    fi

    # Avoid nesting transient scopes when already inside agent-work.slice.
    if grep -q 'agent-work\.slice' /proc/self/cgroup 2>/dev/null; then
      exec "$@"
    fi

    current_adj="$(cat /proc/self/oom_score_adj 2>/dev/null || echo 0)"
    if [ "$current_adj" -lt 500 ] 2>/dev/null; then
      printf '500\n' > /proc/self/oom_score_adj 2>/dev/null || true
    fi

    runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    if [ -S "$runtime_dir/bus" ] && command -v systemd-run >/dev/null 2>&1; then
      export XDG_RUNTIME_DIR="$runtime_dir"
      exec systemd-run --user --scope --quiet \
        --slice=agent-work.slice \
        --property=OOMPolicy=continue \
        --same-dir \
        -- "$@"
    fi

    exec "$@"
  '';

  antigravityIdeWrapped = pkgs.symlinkJoin {
    name = "antigravity-ide-wrapped";
    paths = [ pkgs.unstable.antigravity-ide-fhs ];
    postBuild = ''
      rm -f "$out/bin/antigravity-ide"
      cat > "$out/bin/antigravity-ide" <<'EOF'
      #!${pkgs.bash}/bin/bash
      exec ${agentRun}/bin/agent-run "${pkgs.unstable.antigravity-ide-fhs}/bin/antigravity-ide" "$@"
      EOF
      chmod +x "$out/bin/antigravity-ide"
    '';
  };

  gamemodeCgroupHelper = pkgs.writeShellScriptBin "axiom-gamemode-cgroup" ''
    set -euo pipefail

    case "''${1:-}" in
      --on)
        mem_high="${gamemodeMemoryHigh}"
        cpu_quota="${gamemodeCpuQuota}"
        cpu_weight="${gamemodeCpuWeight}"
        io_weight="${gamemodeIoWeight}"
        ;;
      --off)
        mem_high="${normalMemoryHigh}"
        cpu_quota=""
        cpu_weight="${normalCpuWeight}"
        io_weight="${normalIoWeight}"
        ;;
      *)
        echo "Usage: axiom-gamemode-cgroup --on|--off" >&2
        exit 2
        ;;
    esac

    ${pkgs.systemd}/bin/systemctl set-property --runtime agent-work.slice \
      "MemoryHigh=$mem_high" "CPUQuota=$cpu_quota" \
      "CPUWeight=$cpu_weight" "IOWeight=$io_weight" 2>/dev/null || true

    while read -r sid _rest; do
      [ -n "$sid" ] || continue
      remote=""
      scope=""
      while IFS='=' read -r k v; do
        case "$k" in
          Remote) remote="$v" ;;
          Scope) scope="$v" ;;
        esac
      done < <(${pkgs.systemd}/bin/loginctl show-session "$sid" -p Remote -p Scope 2>/dev/null || true)

      if [ "$remote" = "yes" ] && [ -n "$scope" ]; then
        ${pkgs.systemd}/bin/systemctl set-property --runtime "$scope" \
          "MemoryHigh=$mem_high" "CPUQuota=$cpu_quota" \
          "CPUWeight=$cpu_weight" "IOWeight=$io_weight" 2>/dev/null || true
      fi
    done < <(${pkgs.systemd}/bin/loginctl list-sessions --no-legend 2>/dev/null || true)
  '';

  wowGamemodeWatcher = pkgs.writeShellScript "wow-gamemode-watcher" ''
    set -u

    declare -A registered=()

    while true; do
      # Drop exited PIDs from local tracking; gamemoded auto-unregisters them.
      for pid in "''${!registered[@]}"; do
        if [ ! -d "/proc/$pid" ]; then
          unset 'registered[$pid]'
        fi
      done

      for comm_file in /proc/[0-9]*/comm; do
        [ -r "$comm_file" ] || continue
        read -r comm < "$comm_file" 2>/dev/null || continue
        case "$comm" in
          Wow.exe|WowClassic.exe|WowT.exe|WowB.exe|WowClassicT.exe)
            pid="''${comm_file#/proc/}"
            pid="''${pid%/comm}"
            if [ -z "''${registered[$pid]:-}" ]; then
              if ${pkgs.systemd}/bin/busctl --user call \
                com.feralinteractive.GameMode \
                /com/feralinteractive/GameMode \
                com.feralinteractive.GameMode \
                RegisterGameByPID ii "$pid" "$$" >/dev/null 2>&1; then
                registered[$pid]=1
              fi
            fi
            ;;
        esac
      done

      sleep 3
    done
  '';
in
{
  # Tune kernel VM behavior for a large zstd zram swap backed by NVMe fallback swap.
  boot.kernel.sysctl = {
    "vm.swappiness" = 120;
    "vm.page-cluster" = 0;
    "vm.watermark_boost_factor" = 0;
    "vm.watermark_scale_factor" = 125;
  };

  # Use earlyoom for per-process OOM protection before swap thrashing stalls
  # the desktop, instead of cgroup-wide systemd-oomd kills.
  systemd.oomd.enable = false;
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 5;
    freeMemKillThreshold = 2;
    freeSwapThreshold = 10;
    freeSwapKillThreshold = 5;
    extraArgs = [
      "--prefer"
      "^(cc1|rustc|ld|lld|mold|ninja|make|cargo|cmake|python|node|go|java|pytest|vitest|tsc|esbuild|webpack|clang)"
      "--avoid"
      "^(Hyprland|\\.Hyprland|quickshell|\\.quickshell|pipewire|wireplumber|steam|gamescope|wine|proton|Wow|Battle\\.net|sshd|language_server|antigravity|clash|mihomo|verge-mihomo|cloudflared|systemd|dbus)"
    ];
  };

  # System-level cgroup hierarchy:
  # - system.slice reserves budget for critical access/network services.
  # - user.slice -> user-<uid>.slice -> user@<uid>.service propagates MemoryLow
  #   protection down to desktop session.slice and app.slice, while sibling
  #   agent-work.slice and remote SSH session-*.scope stay at MemoryLow=0.
  systemd.slices = {
    system.sliceConfig = {
      MemoryMin = "512M";
      MemoryLow = "2G";
    };

    user.sliceConfig = {
      MemoryLow = "16G";
    };

    "user-${uid}".sliceConfig = {
      MemoryLow = "16G";
    };

    agent-work.sliceConfig = {
      MemoryAccounting = true;
      CPUAccounting = true;
      IOAccounting = true;
      MemoryLow = "0";
      MemoryHigh = normalMemoryHigh;
      MemoryMax = "infinity";
      MemorySwapMax = normalMemorySwapMax;
      CPUWeight = lib.toInt normalCpuWeight;
      IOWeight = lib.toInt normalIoWeight;
    };
  };

  systemd.services = lib.genAttrs accessServices (name: {
    serviceConfig = {
      MemoryAccounting = true;
      MemoryMin = "32M";
      MemoryLow = "128M";
      ManagedOOMPreference = "omit";

      # OpenSSH protects its listener with -1000 and restores the startup
      # value for connections. Starting it at -900 also protects every job
      # launched over SSH, so ordinary sessions must inherit zero instead.
      OOMScoreAdjust = lib.mkForce (if name == "sshd" then 0 else -900);
    } // lib.optionalAttrs (name == "sshd") {
      OOMPolicy = "continue";
    };
  }) // {
    "user@${uid}" = {
      overrideStrategy = "asDropin";
      serviceConfig = {
        MemoryLow = "16G";
        CPUWeight = 500;
        IOWeight = 500;
      };
    };

    opencode-server.serviceConfig = {
      Slice = "agent-work.slice";
      OOMScoreAdjust = 500;
      OOMPolicy = "continue";
    };
  };

  # Soft-cap remote SSH sessions (including Antigravity Hub's agy-hub-ssh daemon
  # and child compilers/workers) without a hard MemoryMax wall; low CPU/IO weight
  # lets desktop and games preempt freely.
  systemd.units."session-.scope.d/50-agent-limits.conf".text = ''
    [Scope]
    MemoryAccounting=yes
    CPUAccounting=yes
    IOAccounting=yes
    MemoryLow=0
    MemoryHigh=${normalMemoryHigh}
    MemoryMax=infinity
    MemorySwapMax=${normalMemorySwapMax}
    CPUWeight=${normalCpuWeight}
    IOWeight=${normalIoWeight}
    OOMPolicy=continue
  '';

  # User-level slices under user@<uid>.service.
  systemd.user.slices = {
    session.sliceConfig = {
      MemoryLow = "12G";
      CPUWeight = 1000;
      IOWeight = 500;
      ManagedOOMPreference = "omit";
    };

    app.sliceConfig = {
      MemoryLow = "4G";
    };

    agent-work.sliceConfig = {
      MemoryAccounting = true;
      CPUAccounting = true;
      IOAccounting = true;
      MemoryLow = "0";
      MemoryHigh = normalMemoryHigh;
      MemoryMax = "infinity";
      MemorySwapMax = normalMemorySwapMax;
      CPUWeight = lib.toInt normalCpuWeight;
      IOWeight = lib.toInt normalIoWeight;
    };
  };

  # Register actual World of Warcraft game processes with GameMode without
  # triggering GameMode when only the Battle.net launcher is open.
  systemd.user.services.wow-gamemode-watcher = {
    description = "Register running World of Warcraft processes with GameMode";
    wantedBy = [ "default.target" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = wowGamemodeWatcher;
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };

  user.packages = [
    agentRun
    antigravityIdeWrapped
  ];

  environment.systemPackages = [
    gamemodeCgroupHelper
  ];

  # Route interactive codex and pi CLI launches into agent-work.slice without
  # touching the mutable user-managed binaries in ~/.local/bin.
  modules.shell.zsh.rcInit = lib.mkAfter ''
    codex() {
      local bin
      bin=$(whence -p codex) || return 127
      agent-run "$bin" "$@"
    }

    pi() {
      local bin
      bin=$(whence -p pi) || return 127
      agent-run "$bin" "$@"
    }
  '';

  security.sudo.extraRules = [{
    users = [ config.user.name ];
    commands = [{
      command = "${gamemodeCgroupHelper}/bin/axiom-gamemode-cgroup";
      options = [ "NOPASSWD" ];
    }];
  }];

  # Dynamically yield CPU/IO (1000:1 vs session.slice) and lower MemoryHigh
  # while GameMode is active, without imposing a hard OOM wall.
  hey.hooks.gamemode."50-agent-throttle" = ''
    case "''${1:-}" in
      --on)
        ${pkgs.systemd}/bin/systemctl --user set-property --runtime agent-work.slice \
          MemoryHigh=${gamemodeMemoryHigh} CPUQuota=${gamemodeCpuQuota} \
          CPUWeight=${gamemodeCpuWeight} IOWeight=${gamemodeIoWeight} 2>/dev/null || true
        /run/wrappers/bin/sudo -n ${gamemodeCgroupHelper}/bin/axiom-gamemode-cgroup --on 2>/dev/null || true
        ;;
      --off)
        ${pkgs.systemd}/bin/systemctl --user set-property --runtime agent-work.slice \
          MemoryHigh=${normalMemoryHigh} CPUQuota= \
          CPUWeight=${normalCpuWeight} IOWeight=${normalIoWeight} 2>/dev/null || true
        /run/wrappers/bin/sudo -n ${gamemodeCgroupHelper}/bin/axiom-gamemode-cgroup --off 2>/dev/null || true
        ;;
    esac
  '';
}
