{
  description = "SlackFeeder";

  inputs = {
    nixpkgs.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.zst";
    flake-utils.url = "github:numtide/flake-utils";
    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.uv2nix.follows = "uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      pyproject-nix,
      uv2nix,
      pyproject-build-systems,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        inherit (nixpkgs) lib;
        pkgs = nixpkgs.legacyPackages.${system};

        workspace = uv2nix.lib.workspace.loadWorkspace { workspaceRoot = ./.; };

        overlay = lib.composeManyExtensions [
          (workspace.mkPyprojectOverlay {
            sourcePreference = "wheel";
          })
          (final: prev: {
            # These packages ship a legacy setup.py without declaring their build
            # system, so uv2nix has to be told about setuptools explicitly.
            feedgen = prev.feedgen.overrideAttrs (old: {
              nativeBuildInputs =
                (old.nativeBuildInputs or [ ])
                ++ final.resolveBuildSystem {
                  setuptools = [ ];
                };
            });
            slacker = prev.slacker.overrideAttrs (old: {
              nativeBuildInputs =
                (old.nativeBuildInputs or [ ])
                ++ final.resolveBuildSystem {
                  setuptools = [ ];
                };
            });
          })
        ];

        editableOverlay = workspace.mkEditablePyprojectOverlay {
          root = "$REPO_ROOT";
        };

        pythonSet =
          (pkgs.callPackage pyproject-nix.build.packages {
            python = pkgs.python3;
          }).overrideScope
            (
              lib.composeManyExtensions [
                pyproject-build-systems.overlays.wheel
                overlay
              ]
            );

        inherit (pkgs.callPackages pyproject-nix.build.util { }) mkApplication;
      in
      {
        formatter = pkgs.alejandra;

        packages = {
          slackfeeder = mkApplication {
            venv = pythonSet.mkVirtualEnv "slackfeeder-env" workspace.deps.default;
            package = pythonSet.slackfeeder;
          };
          default = self.packages.${system}.slackfeeder;
        };

        devShells.default =
          let
            editablePythonSet = pythonSet.overrideScope editableOverlay;
            virtualenv = editablePythonSet.mkVirtualEnv "slackfeeder-dev-env" workspace.deps.all;
          in
          pkgs.mkShell {
            packages = [
              virtualenv
              pkgs.uv
            ];
            env = {
              UV_NO_SYNC = "1";
              UV_PYTHON = editablePythonSet.python.interpreter;
              UV_PYTHON_DOWNLOADS = "never";
            };
            shellHook = ''
              unset PYTHONPATH
              export REPO_ROOT=$(git rev-parse --show-toplevel)
            '';
          };
      }
    )
    // {
      nixosModules.default =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        with lib;
        {
          options.services.slackfeeder = {
            enable = mkEnableOption "Enable SlackFeeder service";
            package = mkOption {
              default = self.packages.${pkgs.system}.slackfeeder;
              type = types.package;
            };
            Slack = {
              token = mkOption {
                default = null;
                type = types.nullOr types.str;
                description = "Slack OAuth access token";
              };
              token_file = mkOption {
                default = null;
                type = types.nullOr types.str;
                description = "Slack OAuth access token";
              };
            };
            Feed = {
              title = mkOption {
                default = "SlackFeeder";
                type = types.str;
              };
              id = mkOption {
                default = "";
                type = types.str;
              };
              link = {
                href = mkOption {
                  default = "";
                  type = types.str;
                };
                rel = mkOption {
                  default = "self";
                  type = types.str;
                };
              };
              description = mkOption {
                default = "Feed generated from Slack messages.";
                type = types.str;
              };
            };
            Auth = {
              enable = mkOption {
                default = false;
                type = types.bool;
                description = "Enable basic auth";
              };
              htpasswd = mkOption {
                default = null;
                type = types.nullOr types.str;
                description = "Bcrypt password hash";
              };
              htpasswd_file = mkOption {
                default = null;
                type = types.nullOr types.str;
                description = "Bcrypt password hash";
              };
            };
            Network = {
              host = mkOption {
                default = "localhost";
                type = types.str;
              };
              port = mkOption {
                default = 8080;
                type = types.int;
              };
            };
          };

          config = mkIf config.services.slackfeeder.enable {
            environment.etc."slackfeeder.toml".text = with config.services.slackfeeder; ''
              [Slack]
              ${optionalString (Slack.token != null) ''token = "${Slack.token}"''}
              ${optionalString (Slack.token_file != null) ''token_file = "${Slack.token_file}"''}

              [Feed]
              title = "${Feed.title}"
              id = "${Feed.id}"
              link.href = "${Feed.link.href}"
              link.rel = "${Feed.link.rel}"
              description = "${Feed.description}"

              ${optionalString Auth.enable ''
                [Auth]
                enable = ${toString Auth.enable}
                ${optionalString (Auth.htpasswd != null) ''htpasswd = "${Auth.htpasswd}"''}
                ${optionalString (Auth.htpasswd_file != null) ''htpasswd_file = "${Auth.htpasswd_file}"''}
              ''}

              [Network]
              host = "${Network.host}"
              port = ${toString Network.port}
            '';

            systemd.services.slackfeeder = {
              description = "Feed generated from Slack messages.";
              after = [ "network-online.target" ];
              wantedBy = [ "multi-user.target" ];
              path = [ config.services.slackfeeder.package ];
              script = "slackfeeder";
              serviceConfig = {
                ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
                User = "slackfeeder";
                Group = "slackfeeder";
              };
            };

            users.users.slackfeeder = {
              createHome = false;
              isSystemUser = true;
              group = "slackfeeder";
            };
            users.groups.slackfeeder = {
              members = [ "slackfeeder" ];
            };
          };
        };
    };
}
