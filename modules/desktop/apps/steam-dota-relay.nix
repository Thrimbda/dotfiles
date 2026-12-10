{ config, lib, pkgs, ... }:

let
  steam = config.modules.desktop.apps.steam;
  unit = "axiom-dota-relay-refresh";
in
{
  options.modules.desktop.apps.steam.dotaRelayRouting.enable =
    lib.mkEnableOption "direct IPv4 routing for Dota 2 relay UDP traffic";

  config = lib.mkIf (steam.enable && steam.dotaRelayRouting.enable) {
    systemd.services.${unit} = {
      description = "Refresh direct Linux routes for Dota 2 relays";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment.CURL_CA_BUNDLE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = builtins.concatStringsSep " " [
          "${pkgs.python3}/bin/python3"
          "-I"
          "${./steam-dota-relay/refresh.py}"
          "${./steam-dota-relay/bootstrap.json}"
          "${pkgs.iproute2}/bin/ip"
          "${pkgs.curl}/bin/curl"
          (toString config.user.uid)
        ];
        TimeoutStartSec = "45s";
        StateDirectory = unit;
        StateDirectoryMode = "0700";
        UMask = "0077";
        NoNewPrivileges = true;
        CapabilityBoundingSet = "CAP_NET_ADMIN";
        ProtectSystem = "strict";
        ProtectHome = true;
      };
    };

    systemd.timers.${unit} = {
      description = "Check Valve Dota 2 relay addresses every six hours";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnCalendar = "*-*-* 00,06,12,18:00:00 Asia/Shanghai";
        Persistent = true;
      };
    };
  };
}
