{ hey, lib, config, options, pkgs, ... }:

with lib;
with hey.lib;
let cfg = config.modules.services.calibre;
    # nixpkgs 26.11 ships flask-wtf 1.3.0 (requiring wtforms >= 3.3.0) with wtforms 3.2.1.
    calibreWebPackage = pkgs.calibre-web.override {
      python3Packages = pkgs.python3Packages.overrideScope (_: pyPrev: {
        flask-wtf = pyPrev.flask-wtf.overridePythonAttrs (old: rec {
          version = "1.2.2";
          src = pkgs.fetchPypi {
            pname = "flask_wtf";
            inherit version;
            hash = "sha256-edLuHkNs9XC8y32RZTP6GHV6LxjCkKzP+rG5oLaEZms=";
          };
          meta = (old.meta or {}) // {
            broken = false;
          };
        });
      });
    };
in {
  options.modules.services.calibre = with types; {
    enable = mkBoolOpt false;
    user = mkOpt str config.user.name;
    group = mkOpt str (config.user.group or "users");
  };

  config = mkIf cfg.enable {
    services.calibre-web = {
      enable = true;
      package = calibreWebPackage;

      listen = {
        ip = "0.0.0.0";
      };

      user = cfg.user;
      group = cfg.group;

      options = {
        enableBookUploading = true;
      };

      openFirewall = true;
    };

    # networking.firewall.allowedTCPPorts = [ 8080 ];
  };
}
