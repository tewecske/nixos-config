# One-time PostgreSQL major upgrade by dump and restore. Delete this file (and its import in
# hosts/tewenixsrv) once the upgrade is done and the old data directory is gone.
#
# Run it BEFORE switching to the configuration with the new major version:
#   nix build ~/nixos-config#nixosConfigurations.tewenixsrv.config.system.build.postgresql-upgrade
#   sudo ./result/bin/postgresql-upgrade
#   sudo nixos-rebuild switch --flake ~/nixos-config#tewenixsrv
#
# The old cluster is only read. It is stopped at the very end, after every table's row count
# matched; any earlier failure removes the new directory and restarts the apps.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.postgresql;
  backupMount = "/mnt/seagate";
  backupDir = "${backupMount}/backup/db";
  # Everything that writes to the database.
  apps = [ "gathedge-backend.service" ];
in
{
  system.build.postgresql-upgrade = pkgs.writeShellApplication {
    name = "postgresql-upgrade";
    runtimeInputs = with pkgs; [
      cfg.finalPackage
      coreutils
      diffutils
      gnugrep
      gnused
      gzip
      systemd
      util-linux
    ];
    text = ''
      new=${cfg.dataDir}
      major=${lib.versions.major cfg.package.version}
      port=${toString cfg.settings.port}
      apps=(${lib.escapeShellArgs apps})
      export LOCALE_ARCHIVE=${config.i18n.glibcLocales}/lib/locale/locale-archive
      umask 077
      cd /

      say() { printf '\n==> %s\n' "$*"; }
      die() { echo "ERROR: $*" >&2; exit 1; }
      as_pg() { runuser -u postgres -- "$@"; }
      oldsql() { as_pg psql -X -v ON_ERROR_STOP=1 -At -h /run/postgresql -p "$port" "$@"; }
      newsql() { as_pg psql -X -v ON_ERROR_STOP=1 -At -h "$tmp" -p "$port" "$@"; }

      # Exact row count of every table in every database.
      counts() {
        local db
        "$1" -d postgres -c "select datname from pg_database where datallowconn order by datname collate \"C\"" > "$tmp/dbs"
        while read -r db; do
          "$1" -d "$db" -c "select current_database(), n.nspname, c.relname,
              (xpath('/row/n/text()', query_to_xml(format('select count(*) as n from %I.%I', n.nspname, c.relname), false, true, ''')))[1]
            from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where c.relkind = 'r' and n.nspname not in ('pg_catalog', 'information_schema') and n.nspname !~ '^pg_'
            order by n.nspname collate \"C\", c.relname collate \"C\"" < /dev/null
        done < "$tmp/dbs"
      }

      [ "$(id -u)" = 0 ] || die "run this with sudo"
      systemctl is-active --quiet postgresql.service || die "PostgreSQL is not running"
      mountpoint -q ${backupMount} || die "${backupMount} is not mounted"
      [ -d ${backupDir} ] || die "${backupDir} does not exist"
      [ ! -e "$new" ] || die "$new already exists; nothing was changed"

      tmp=$(mktemp -d /run/postgresql-upgrade.XXXXXX)
      chown postgres:postgres "$tmp"
      started=() created="" finished=""
      cleanup() {
        local rc=$?
        if [ -z "$finished" ]; then
          echo "FAILED: the old cluster is untouched; undoing" >&2
          if [ -n "$created" ]; then
            as_pg pg_ctl -D "$new" -m immediate -w stop > /dev/null 2>&1 || true
            rm -rf "$new"
          fi
          systemctl start postgresql.target || true
          [ "''${#started[@]}" = 0 ] || systemctl start "''${started[@]}" || true
        fi
        rm -rf "$tmp"
        exit "$rc"
      }
      trap cleanup EXIT

      old=$(oldsql -d postgres -c "show data_directory")
      oldnum=$(oldsql -d postgres -c "show server_version_num")
      [ $((oldnum / 10000)) -lt "$major" ] || die "the running server is already version $((oldnum / 10000))"
      if grep -qE '^[^#]' "$old/postgresql.auto.conf" 2> /dev/null; then
        echo "note: $old/postgresql.auto.conf has ALTER SYSTEM settings that are NOT carried over:"
        grep -E '^[^#]' "$old/postgresql.auto.conf"
      fi
      size=$(du -sm "$old" | cut -f1)
      free=$(df -m --output=avail /var/lib/postgresql | tail -1)
      [ "$free" -gt $((size * 2)) ] || die "not enough space: $old is $size MB, $free MB free"

      say "Stopping the apps"
      for unit in "''${apps[@]}"; do
        if systemctl is-active --quiet "$unit"; then
          started+=("$unit")
          systemctl stop "$unit"
        fi
      done

      dump=${backupDir}/pre-pg$major-$(date +%F-%H%M%S).sql.gz
      say "Dumping $old to $dump"
      as_pg pg_dumpall -h /run/postgresql -p "$port" | gzip -1 > "$dump"
      chown --reference=${backupDir} "$dump"
      sync "$dump"
      counts oldsql > "$tmp/old.counts"

      say "Creating the version $major cluster in $new"
      created=1
      install -d -m 0700 -o postgres -g postgres "$new"
      collate=$(oldsql -d postgres -c "select datcollate from pg_database where datname = 'template1'")
      ctype=$(oldsql -d postgres -c "select datctype from pg_database where datname = 'template1'")
      encoding=$(oldsql -d postgres -c "select pg_encoding_to_char(encoding) from pg_database where datname = 'template1'")
      as_pg initdb -D "$new" -U postgres -E "$encoding" --lc-collate="$collate" --lc-ctype="$ctype" > "$tmp/initdb.log" \
        || { cat "$tmp/initdb.log" >&2; die "initdb failed"; }
      # Private socket only, so nothing else can connect.
      as_pg pg_ctl -D "$new" -w -l "$new/upgrade.log" \
        -o "-c listen_addresses= -c unix_socket_directories=$tmp -c port=$port -c max_wal_size=4GB" start > /dev/null

      say "Restoring"
      # initdb already made the postgres role; drop only that one statement.
      zcat "$dump" | sed '0,/^CREATE ROLE postgres;$/{/^CREATE ROLE postgres;$/d}' | newsql -q -d postgres > /dev/null
      as_pg vacuumdb -h "$tmp" -p "$port" --all --analyze-only --quiet

      say "Comparing row counts"
      counts newsql > "$tmp/new.counts"
      [ -s "$tmp/old.counts" ] || die "no tables found to compare"
      diff "$tmp/old.counts" "$tmp/new.counts" || die "row counts differ"
      echo "$(wc -l < "$tmp/new.counts") tables match"

      say "Stopping both clusters"
      as_pg pg_ctl -D "$new" -m fast -w stop > /dev/null
      rm -f "$new/upgrade.log"
      systemctl stop postgresql.target postgresql.service
      finished=1

      say "Done. The apps stay down until you switch to the new configuration:"
      echo "  sudo nixos-rebuild switch --flake ~/nixos-config#${config.networking.hostName}"
      echo "To go back instead: sudo systemctl start postgresql.target ''${started[*]}"
      echo "The old cluster is still in $old."
    '';
  };
}
