{ config, lib, pkgs, ... }:

# Gitea and PostgreSQL 17 from nixpkgs' modules, with Gitea's built-in SSH
# server for Git over SSH and Git LFS enabled.
#
# State layout:
#   /pool/gitea/repositories   Git repositories (DATA_DIR path variable)
#   /pool/gitea/lfs            Git LFS objects
#   /pool/gitea/data           attachments, avatars, packages, SSH host keys
#   /var/lib/gitea/custom/conf secret_key, internal_token, JWT secrets, app.ini
#   /var/backup/postgresql     PostgreSQL dump for backups

let
  httpPort = 3000;
  sshHostPort = 222;
  sshListenPort = 2222;
  dataDir = "/pool/gitea";
  stateDir = "/var/lib/gitea";
  exe = lib.getExe config.services.gitea.package;
  runConfig = "${stateDir}/custom/conf/app.ini";
  stageDir = "/run/gitea/homelab";

  # Copies only the variables this service needs from root-owned /run/secrets
  # into a gitea-owned runtime directory. Runs as root ("+") before preStart;
  # preStart removes the directory before gitea web starts.
  stageSecrets = pkgs.writeShellScript "gitea-stage-secrets" ''
    set -eu
    umask 077
    rm -rf ${stageDir}
    install -d -m 0700 -o gitea -g gitea ${stageDir}
    for name in HOMELAB_DOMAIN ADMIN_PASSWORD OIDC_ISSUER_URL OIDC_CLIENT_ID OIDC_CLIENT_SECRET; do
      if [ -s "/run/secrets/$name" ]; then
        install -m 0400 -o gitea -g gitea "/run/secrets/$name" "${stageDir}/$name"
      fi
    done
  '';
in
{
  services.gitea = {
    enable = true;
    appName = "Gitea";
    user = "gitea";
    group = "gitea";
    inherit stateDir;
    repositoryRoot = "${dataDir}/repositories";

    lfs = {
      enable = true;
      contentDir = "${dataDir}/lfs";
    };

    database = {
      type = "postgres";
      createDatabase = true;
    };

    settings = {
      server = {
        PROTOCOL = "http";
        HTTP_ADDR = "0.0.0.0";
        HTTP_PORT = httpPort;
        # Replaced in preStart with https://git.<HOMELAB_DOMAIN>/.
        ROOT_URL = "https://git.homelab.invalid/";
        APP_DATA_PATH = "${dataDir}/data";
        DISABLE_SSH = false;
        START_SSH_SERVER = true;
        BUILTIN_SSH_SERVER_USER = "git";
        SSH_CREATE_AUTHORIZED_KEYS_FILE = false;
        SSH_LISTEN_HOST = "0.0.0.0";
        SSH_LISTEN_PORT = sshListenPort;
        SSH_PORT = sshHostPort;
      };

      session = {
        COOKIE_SECURE = true;
      };

      service = {
        DISABLE_REGISTRATION = true;
      };

      oauth2_client = {
        ENABLE_AUTO_REGISTRATION = true;
        USERNAME = "preferred_username";
        OPENID_CONNECT_SCOPES = "email profile";
        ACCOUNT_LINKING = "login";
      };

      actions = {
        ENABLED = false;
      };

      security = {
        REVERSE_PROXY_TRUSTED_PROXIES = "10.99.0.0/16,127.0.0.0/8";
      };

      "cron.update_checker" = {
        ENABLED = false;
      };
    };
  };

  # Pinned: a new major version needs a dump and restore.
  services.postgresql.package = pkgs.postgresql_17;

  # A dump next to the database: it restores where a copy of a running
  # Postgres data directory may not. The manifest names the dump unit as the
  # backup's prepare step, so a backup run takes a fresh dump first.
  services.postgresqlBackup = {
    enable = true;
    databases = [ "gitea" ];
    location = "/var/backup/postgresql";
    compression = "zstd";
    startAt = "*-*-* 02:30:00";
  };

  systemd.tmpfiles.rules = [
    "d '${dataDir}/data' 0750 gitea gitea - -"
  ];

  systemd.services.gitea = {
    serviceConfig = {
      # PrivateUsers conflicts with host-matched stack ids on DATA_DIR inside
      # systemd-nspawn's user namespace.
      PrivateUsers = lib.mkForce false;
      ReadWritePaths = [ dataDir ];
      ExecStartPre = lib.mkBefore [ "+${stageSecrets}" ];
    };

    # Runs as gitea right after nixpkgs' preStart (app.ini generation and
    # database migration): substitutes HOMELAB_DOMAIN into ROOT_URL, creates
    # the initial admin account on first boot, and syncs the OIDC auth source.
    preStart = lib.mkAfter ''
      trap 'rm -rf ${stageDir}' EXIT

      domain=""
      if [ -s "${stageDir}/HOMELAB_DOMAIN" ]; then
        domain=$(cat "${stageDir}/HOMELAB_DOMAIN")
        printf 'https://git.%s/' "$domain" > "${stageDir}/root_url"
        chmod u+w '${runConfig}'
        ${pkgs.replace-secret}/bin/replace-secret 'https://git.homelab.invalid/' "${stageDir}/root_url" '${runConfig}'
        chmod u-w '${runConfig}'
      fi

      # Create an initial admin account on first boot when no admin exists yet.
      if ! ${exe} admin user list --admin | ${pkgs.coreutils}/bin/tail -n +2 | ${pkgs.gnugrep}/bin/grep -q '[^[:space:]]'; then
        if [ -s "${stageDir}/ADMIN_PASSWORD" ]; then
          admin_pass=$(cat "${stageDir}/ADMIN_PASSWORD")
        else
          admin_pass=$(${pkgs.openssl}/bin/openssl rand -base64 18 | ${pkgs.coreutils}/bin/tr -d '\n')
          (
            umask 077
            printf '%s\n' "$admin_pass" > '${stateDir}/first-admin-password.tmp'
            chmod 0600 '${stateDir}/first-admin-password.tmp'
            mv '${stateDir}/first-admin-password.tmp' '${stateDir}/first-admin-password'
          )
        fi
        admin_email="admin@git.''${domain:-homelab.local}"
        ${exe} admin user create \
          --admin \
          --username admin \
          --email "$admin_email" \
          --password "$admin_pass" \
          --must-change-password=false
      fi

      # Configure sign-in through an OIDC provider when all three variables are set.
      issuer=""
      client=""
      secret=""
      [ -s "${stageDir}/OIDC_ISSUER_URL" ] && issuer=$(cat "${stageDir}/OIDC_ISSUER_URL")
      [ -s "${stageDir}/OIDC_CLIENT_ID" ] && client=$(cat "${stageDir}/OIDC_CLIENT_ID")
      [ -s "${stageDir}/OIDC_CLIENT_SECRET" ] && secret=$(cat "${stageDir}/OIDC_CLIENT_SECRET")

      oidc_id=$(${exe} admin auth list | ${pkgs.gawk}/bin/awk 'NR > 1 && $2 == "OIDC" { print $1; exit }')
      if [ -n "$issuer" ] && [ -n "$client" ] && [ -n "$secret" ]; then
        discovery="''${issuer%/}"
        case "$discovery" in
          */.well-known/openid-configuration) ;;
          *) discovery="$discovery/.well-known/openid-configuration" ;;
        esac
        if [ -n "$oidc_id" ]; then
          if ${exe} admin auth update-oauth \
            --id "$oidc_id" \
            --name OIDC \
            --provider openidConnect \
            --key "$client" \
            --secret "$secret" \
            --auto-discover-url "$discovery" \
            --scopes email --scopes profile; then
            touch '${stateDir}/.oidc-managed'
          else
            echo "warning: could not update OIDC auth source from $discovery" >&2
          fi
        else
          if ${exe} admin auth add-oauth \
            --name OIDC \
            --provider openidConnect \
            --key "$client" \
            --secret "$secret" \
            --auto-discover-url "$discovery" \
            --scopes email --scopes profile; then
            touch '${stateDir}/.oidc-managed'
          else
            echo "warning: could not add OIDC auth source from $discovery" >&2
          fi
        fi
      elif [ -f '${stateDir}/.oidc-managed' ]; then
        if [ -n "$oidc_id" ]; then
          if ${exe} admin auth delete --id "$oidc_id"; then
            rm -f '${stateDir}/.oidc-managed'
          else
            echo "warning: OIDC auth source (id $oidc_id) still has linked users; remove it in Site Administration" >&2
          fi
        else
          rm -f '${stateDir}/.oidc-managed'
        fi
      fi
    '';
  };

  environment.systemPackages = [ pkgs.zstd ];
}
