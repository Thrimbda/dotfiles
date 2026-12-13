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

  # Avoid cgroup v2 MemoryHigh livelocks: do not throttle active compute working
  # sets below physical RAM when not gaming. Instead, keep swap small (8G zram,
  # no disk swap), bound background swap usage inside zram, protect the desktop
  # and games via MemoryLow + CPU/IO weights, and let nohang's PSI monitor
  # fail-fast kill a single runaway worker before thrashing stalls the host.
  normalMemorySwapMax = "6G";
  normalCpuWeight = "20";
  normalIoWeight = "20";

  gamemodeMemorySwapMax = "4G";
  gamemodeCpuQuota = "1600%";
  gamemodeCpuWeight = "1";
  gamemodeIoWeight = "1";

  nohangConfig = pkgs.writeText "nohang.conf" ''
zram_checking_enabled = False

psi_checking_enabled = True
psi_path = /proc/pressure/memory
psi_metrics = full_avg10
psi_excess_duration = 15
psi_post_action_delay = 10

fill_rate_mem = 6000
fill_rate_swap = 2000
fill_rate_zram = 4000
max_sleep = 3
min_sleep = 0.1

post_action_gui_notifications = False
hide_corrective_action_type = False
low_memory_warnings_enabled = False
warning_exe =
warning_threshold_min_mem = 15 %
warning_threshold_min_swap = 40 %
warning_threshold_max_zram = 75 %
warning_threshold_max_psi = 20
min_post_warning_delay = 60
env_cache_time = 300

soft_threshold_min_mem = 6 %
soft_threshold_min_swap = 30 %
soft_threshold_max_zram = 80 %
soft_threshold_max_psi = 40

hard_threshold_min_mem = 3 %
hard_threshold_min_swap = 15 %
hard_threshold_max_zram = 90 %
hard_threshold_max_psi = 75

ignore_positive_oom_score_adj = False

@BADNESS_ADJ_RE_NAME  300 /// ^(cc1|rustc|ld|lld|mold|ninja|make|cargo|cmake|python|node|go|java|pytest|vitest|tsc|esbuild|webpack|clang)
@BADNESS_ADJ_RE_NAME -400 /// ^(Hyprland|\.Hyprland|quickshell|\.quickshell|pipewire|wireplumber|steam|gamescope|wine|proton|Wow|Battle\.net|sshd|language_server|antigravity|clash|mihomo|verge-mihomo|cloudflared|systemd|dbus)
@BADNESS_ADJ_RE_CGROUP_V2  150 /// (agent-work\.slice|session-[0-9]+\.scope)
@BADNESS_ADJ_RE_CGROUP_V2 -200 /// /session\.slice/
@BADNESS_ADJ_RE_CGROUP_V2 -300 /// ^/system\.slice/

max_soft_exit_time = 10
post_kill_exe =
min_badness = 1
post_soft_action_delay = 3
post_zombie_delay = 0.1
victim_cache_time = 10
exe_timeout = 20

print_config_at_startup = False
print_mem_check_results = False
min_mem_report_interval = 60
print_proc_table = False
extra_table_info = None
print_victim_status = True
print_victim_cmdline = False
max_victim_ancestry_depth = 3
print_statistics = True
debug_psi = False
debug_gui_notifications = False
debug_sleep = False
debug_threading = False
separate_log = False
'';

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

  gamemodeCgroupHelper = pkgs.writeShellScriptBin "axiom-gamemode-cgroup" ''
    set -euo pipefail

    case "''${1:-}" in
      --on)
        swap_max="${gamemodeMemorySwapMax}"
        cpu_quota="${gamemodeCpuQuota}"
        cpu_weight="${gamemodeCpuWeight}"
        io_weight="${gamemodeIoWeight}"
        ;;
      --off)
        swap_max="${normalMemorySwapMax}"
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
      "MemoryHigh=infinity" "MemorySwapMax=$swap_max" \
      "CPUQuota=$cpu_quota" "CPUWeight=$cpu_weight" "IOWeight=$io_weight" 2>/dev/null || true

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
          "MemoryHigh=infinity" "MemorySwapMax=$swap_max" \
          "CPUQuota=$cpu_quota" "CPUWeight=$cpu_weight" "IOWeight=$io_weight" 2>/dev/null || true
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
  # Keep /tmp on the NVMe root filesystem instead of RAM-backed tmpfs: AI
  # agents and Rust/Python builds regularly write multi-GB artifacts into /tmp,
  # which previously pinned 16+ GiB in RAM/zram and triggered premature nohang
  # kills.
  boot.tmp = {
    useTmpfs = false;
    cleanOnBoot = true;
  };

  # Tune kernel VM behavior for an 8G zstd zram swap without disk swap.
  boot.kernel.sysctl = {
    "vm.swappiness" = 60;
    "vm.page-cluster" = 0;
    "vm.watermark_boost_factor" = 0;
    "vm.watermark_scale_factor" = 125;
  };

  # Use nohang for PSI-aware, per-process OOM protection so swap thrashing
  # livelocks terminate a single runaway worker quickly instead of stalling the
  # host or killing an entire SSH/desktop cgroup.
  systemd.oomd.enable = false;
  services.earlyoom.enable = false;
  services.nohang = {
    enable = true;
    configPath = nohangConfig;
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
      MemoryHigh = "infinity";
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

  # Keep remote SSH sessions (including Antigravity Hub's agy-hub-ssh daemon
  # and child compilers/workers) out of MemoryHigh livelocks while capping
  # their swap footprint inside zram and letting desktop/games preempt CPU/IO.
  systemd.units."session-.scope.d/50-agent-limits.conf".text = ''
    [Scope]
    MemoryAccounting=yes
    CPUAccounting=yes
    IOAccounting=yes
    MemoryLow=0
    MemoryHigh=infinity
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
      MemoryHigh = "infinity";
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

  modules.desktop.apps.antigravity.execPrefix = [ "${agentRun}/bin/agent-run" ];

  user.packages = [
    agentRun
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

  # Dynamically yield CPU/IO (1000:1 vs session.slice) and tighten swap budget
  # while GameMode is active, without imposing a MemoryHigh livelock.
  hey.hooks.gamemode."50-agent-throttle" = ''
    case "''${1:-}" in
      --on)
        ${pkgs.systemd}/bin/systemctl --user set-property --runtime agent-work.slice \
          MemoryHigh=infinity MemorySwapMax=${gamemodeMemorySwapMax} \
          CPUQuota=${gamemodeCpuQuota} CPUWeight=${gamemodeCpuWeight} \
          IOWeight=${gamemodeIoWeight} 2>/dev/null || true
        /run/wrappers/bin/sudo -n ${gamemodeCgroupHelper}/bin/axiom-gamemode-cgroup --on 2>/dev/null || true
        ;;
      --off)
        ${pkgs.systemd}/bin/systemctl --user set-property --runtime agent-work.slice \
          MemoryHigh=infinity MemorySwapMax=${normalMemorySwapMax} \
          CPUQuota= CPUWeight=${normalCpuWeight} \
          IOWeight=${normalIoWeight} 2>/dev/null || true
        /run/wrappers/bin/sudo -n ${gamemodeCgroupHelper}/bin/axiom-gamemode-cgroup --off 2>/dev/null || true
        ;;
    esac
  '';
}
