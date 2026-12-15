# PostgreSQL — one cluster shared by every app on the host, plus its nightly local backup.
#
# App modules only add their own database, role and pg_hba lines (see modules/gathedge.nix).
{
  config,
  pkgs,
  ...
}:
let
  backupMount = "/mnt/seagate";
  backupDir = "${backupMount}/backup/db";
  retentionDays = 30;
in
{
  services.postgresql = {
    enable = true;
    # Pinned rather than left to the nixpkgs default: each major version has its own data
    # directory (/var/lib/postgresql/<major>), and NixOS does not migrate the data. Changing
    # this without migrating first starts an empty cluster; see modules/postgresql-upgrade.nix.
    package = pkgs.postgresql_18;
  };

  # Every database and role, nightly. Restore into an empty cluster of the same or a newer
  # major version:
  #   zcat all-YYYY-MM-DD.sql.gz | sudo -u postgres psql -d postgres
  # ("role postgres already exists" is expected.)
  systemd.services.postgresql-backup = {
    description = "Nightly dump of all PostgreSQL databases to ${backupDir}";
    requires = [ "postgresql.target" ];
    # Ordering only, so a catch-up run at boot waits for the disk. The script checks the mount.
    after = [
      "postgresql.target"
      "mnt-seagate.mount"
    ];
    path = with pkgs; [
      config.services.postgresql.finalPackage
      coreutils
      findutils
      gzip
      util-linux
    ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      umask 077

      # Without the disk this would quietly fill the root filesystem.
      if ! mountpoint -q ${backupMount}; then
        echo "${backupMount} is not mounted; refusing to back up" >&2
        exit 1
      fi

      out="${backupDir}/all-$(date +%F).sql.gz"
      trap 'rm -f "$out.partial"' EXIT
      runuser -u postgres -- pg_dumpall -p ${toString config.services.postgresql.settings.port} \
        | gzip > "$out.partial"
      chown --reference=${backupDir} "$out.partial"
      sync "$out.partial"
      mv "$out.partial" "$out"

      # Only this job's own files, and only after a good dump.
      find ${backupDir} -maxdepth 1 -type f \
        -name 'all-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].sql.gz' \
        -mtime +${toString retentionDays} -delete
    '';
  };

  systemd.timers.postgresql-backup = {
    description = "Nightly PostgreSQL backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 02:00:00";
      Persistent = true;
    };
  };
}
