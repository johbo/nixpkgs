{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.versitygw;

  backendArgs =
    {
      posix =
        lib.optionals (cfg.posix.sidecarDirectory != null) [
          "--sidecar"
          cfg.posix.sidecarDirectory
        ]
        ++ lib.optional cfg.posix.disableCopyFileRange "--disable-copy-file-range"
        ++ [ cfg.posix.rootDirectory ];
    }
    .${cfg.backend};

  args =
    lib.concatMap (address: [
      "--port"
      address
    ]) cfg.listenAddresses
    ++ lib.concatMap (address: [
      "--admin-port"
      address
    ]) cfg.adminListenAddresses
    ++ [
      "--region"
      cfg.region
    ]
    ++ lib.optionals (cfg.tls.certificateFile != null) [
      "--cert"
      cfg.tls.certificateFile
      "--key"
      cfg.tls.keyFile
    ]
    ++ lib.optionals (cfg.healthPath != null) [
      "--health"
      cfg.healthPath
    ]
    ++ lib.optionals (cfg.iamDirectory != null) [
      "--iam-dir"
      cfg.iamDirectory
    ]
    ++ lib.optional cfg.readOnly "--readonly"
    ++ cfg.extraArgs
    ++ [ cfg.backend ]
    ++ backendArgs;

  requiredPaths =
    lib.optional (cfg.backend == "posix") cfg.posix.rootDirectory
    ++ lib.optional (
      cfg.backend == "posix" && cfg.posix.sidecarDirectory != null
    ) cfg.posix.sidecarDirectory
    ++ lib.optional (cfg.iamDirectory != null) cfg.iamDirectory;
in
{
  meta.maintainers = with lib.maintainers; [ johbo ];

  options.services.versitygw = {
    enable = lib.mkEnableOption "the Versity S3 gateway";

    package = lib.mkPackageOption pkgs "versitygw" { };

    backend = lib.mkOption {
      type = lib.types.enum [ "posix" ];
      default = "posix";
      description = ''
        The storage backend the gateway translates S3 requests to.
      '';
    };

    listenAddresses = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ":7070" ];
      description = ''
        Addresses the S3 API listens on, each `<ip>:<port>` or `:<port>`.
      '';
    };

    adminListenAddresses = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "127.0.0.1:7080" ];
      description = ''
        Addresses the admin API listens on. Account management is only
        reachable through this API, so leaving it empty means the gateway
        serves the root account alone.
      '';
    };

    region = lib.mkOption {
      type = lib.types.str;
      default = "us-east-1";
      description = ''
        The S3 region string the gateway reports and signs against.
      '';
    };

    rootCredentialsFile = lib.mkOption {
      type = lib.types.path;
      example = "/run/secrets/versitygw-root";
      description = ''
        File setting `ROOT_ACCESS_KEY_ID` and `ROOT_SECRET_ACCESS_KEY`, in
        the format of an `EnvironmentFile=` as described by
        {manpage}`systemd.exec(5)`. The gateway refuses to start without
        root credentials, and passing them as arguments instead would
        expose them in the process table.
      '';
    };

    tls = {
      certificateFile = lib.mkOption {
        type = with lib.types; nullOr path;
        default = null;
        description = ''
          TLS certificate to serve. Setting it makes every listener a TLS
          listener, so the gateway then speaks no plain HTTP at all.

          {command}`systemctl reload versitygw` re-reads this file and the
          key without interrupting the service.
        '';
      };

      keyFile = lib.mkOption {
        type = with lib.types; nullOr path;
        default = null;
        description = ''
          Private key belonging to {option}`services.versitygw.tls.certificateFile`.
        '';
      };
    };

    healthPath = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      example = "/health";
      description = ''
        Path serving an unauthenticated health check over `GET`. Must
        begin with a `/`.
      '';
    };

    iamDirectory = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = ''
        Directory for the internal IAM service, holding the accounts
        beyond the root account. The gateway writes the secrets there in
        cleartext, so it wants a location protected accordingly.
      '';
    };

    readOnly = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Allow only read operations across the whole gateway.
      '';
    };

    posix = {
      rootDirectory = lib.mkOption {
        type = lib.types.path;
        example = "/srv/object-store";
        description = ''
          Top level directory of the posix backend. Each subdirectory of
          it is a bucket.

          It must exist and be readable by the service user. The module
          does not create it: the backend is pre-existing storage, often
          a network mount, and creating it early would either delay the
          boot or place it underneath a mount that is not there yet.
        '';
      };

      sidecarDirectory = lib.mkOption {
        type = with lib.types; nullOr path;
        default = null;
        example = "/srv/object-store-metadata";
        description = ''
          Directory holding object metadata, instead of the extended
          attributes the backend uses by default. Required on filesystems
          that carry no extended attributes, NFS among them, where the
          gateway otherwise refuses to start.

          It may not lie inside
          {option}`services.versitygw.posix.rootDirectory`, and must not
          begin with that path as a string either.
        '';
      };

      disableCopyFileRange = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Copy multipart upload parts explicitly rather than with
          `copy_file_range`, which hangs against some NFS servers.
        '';
      };
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "versitygw";
      description = "User account under which the gateway runs.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "versitygw";
      description = "Group under which the gateway runs.";
    };

    extraArgs = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "--quiet" ];
      description = ''
        Extra arguments passed before the backend subcommand.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.tls.certificateFile == null) == (cfg.tls.keyFile == null);
        message = "services.versitygw: tls.certificateFile and tls.keyFile must be set together.";
      }
      {
        assertion = cfg.healthPath == null || lib.hasPrefix "/" cfg.healthPath;
        message = "services.versitygw: healthPath must begin with a '/'.";
      }
      {
        # The gateway's own check compares the two paths as strings without
        # a trailing separator, so a sibling directory whose name merely
        # extends the root's is refused with a message saying it lies
        # inside the root. Catching it here reports the real condition.
        assertion =
          cfg.backend != "posix"
          || cfg.posix.sidecarDirectory == null
          || !(lib.hasPrefix (toString cfg.posix.rootDirectory) (toString cfg.posix.sidecarDirectory));
        message = ''
          services.versitygw: posix.sidecarDirectory must not begin with
          posix.rootDirectory as a path string, or the gateway refuses to start.
        '';
      }
    ];

    systemd.services.versitygw = {
      description = "Versity S3 gateway";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];

      unitConfig.RequiresMountsFor = requiredPaths;

      serviceConfig = {
        ExecStart = lib.escapeShellArgs ([ (lib.getExe cfg.package) ] ++ args);
        ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
        EnvironmentFile = cfg.rootCredentialsFile;
        Type = "simple";
        Restart = "on-failure";
        # A listen address on an interface that appears late is a bind
        # failure, and the default 100ms burns the start limit before it
        # can appear.
        RestartSec = 5;
        User = cfg.user;
        Group = cfg.group;
        LimitNOFILE = 65536;

        # hardening
        AmbientCapabilities = "";
        CapabilityBoundingSet = "";
        DeviceAllow = "";
        DevicePolicy = "closed";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        RemoveIPC = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
        UMask = "0077";

        # Deliberately not PrivateMounts: the backend directory is
        # commonly a network mount, and a private mount namespace would
        # keep the service on the mount it started with rather than the
        # one that is there now.
      };
    };

    users.users = lib.mkIf (cfg.user == "versitygw") {
      versitygw = {
        group = cfg.group;
        isSystemUser = true;
      };
    };

    users.groups = lib.mkIf (cfg.group == "versitygw") {
      versitygw = { };
    };
  };
}
