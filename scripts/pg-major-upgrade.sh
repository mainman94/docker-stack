#!/usr/bin/env bash
# Move one stack's Postgres to a new major by dump and restore.
#
#   scripts/pg-major-upgrade.sh <stack> <db-service>
#
# Run on the deploy host (from the repo root, or with STACKS_DIR set) AFTER the compose change
# that bumps the image is in place, while the DB container still runs the old major.
# A tag bump alone does not upgrade: the parent-mount stacks would init an
# empty cluster in <major>/docker, the PGDATA-pinned ones refuse to start.
#
# The old cluster moves to <path>.pg<old>, the dump goes to <path>.pg<old>.sql.
# Rollback: revert the image tag, `docker compose rm -sf <db>`, empty <path>,
# move the contents of <path>.pg<old> back into it, start the stack.
set -euo pipefail
# The dump holds every row and the password hashes: owner-only.
umask 077

usage="usage: $0 <stack> <db-service>"
stack=${1:?$usage}
db=${2:?$usage}
# STACKS_DIR: where the stacks live on the host (Dockhand keeps its own copy).
dir=${STACKS_DIR:-eggenberg-services}/$stack
env=$dir/.env
[[ -f $env ]] || env=$dir/.env.example

die() { echo "pg-major-upgrade: $*" >&2; exit 1; }
dc() { docker compose --env-file "$env" -f "$dir/docker-compose.yaml" "$@"; }
in_db() { docker exec -i "$1" sh -c "$2"; }

cid=$(dc ps -q "$db")
[[ -n $cid ]] || die "$db is not running; it must still run the old major"
old=$(in_db "$cid" 'psql -U "$POSTGRES_USER" -d postgres -tAc "show server_version_num"')
old=$((old / 10000))
img=$(dc config --images "$db")
new=$(docker run --rm --entrypoint postgres "$img" --version | grep -oE '[0-9]+' | head -1)
((new > old)) || die "$db runs $old, compose has $img ($new): pull the bump first"

# Bind mounts only: the PGDATA-pinned stacks also get an anonymous volume
# from the image's VOLUME /var/lib/postgresql.
src=$(docker inspect -f '{{range .Mounts}}{{if and (eq .Type "bind") (or (eq .Destination "/var/lib/postgresql") (eq .Destination "/var/lib/postgresql/data"))}}{{.Source}}{{end}}{{end}}' "$cid")
[[ -d $src ]] || die "no data bind mount found on $db"
[[ ! -e $src.pg$old ]] || die "$src.pg$old already exists"
dump=$src.pg$old.sql

echo "==> $stack/$db: $old -> $new, data $src"
others=$(dc config --services | grep -vx "$db" || true)
# shellcheck disable=SC2086 # one word per service
[[ -z $others ]] || dc stop $others
in_db "$cid" 'pg_dumpall -U "$POSTGRES_USER"' >"$dump"
echo "==> dumped $(wc -c <"$dump") bytes to $dump"

dc rm -sf "$db"
# Move the contents, not the dir: the mount source keeps its inode (Docker
# Desktop follows a renamed source), and root in the image can move uid-70 files.
mkdir "$src.pg$old"
docker run --rm --entrypoint sh -v "$(dirname "$src")":/p -e S="$(basename "$src")" -e O="pg$old" "$img" \
  -c 'find "/p/$S" -mindepth 1 -maxdepth 1 -exec mv {} "/p/$S.$O/" \; && [ -z "$(ls -A "/p/$S")" ]'
dc up -d "$db"
cid=$(dc ps -q "$db")
# initdb runs a socket-only temporary server first; wait for the real one.
for _ in $(seq 120); do
  docker logs "$cid" 2>&1 | grep -q 'init process complete' &&
    in_db "$cid" 'pg_isready -q -U "$POSTGRES_USER"' && break
  sleep 1
done
in_db "$cid" 'pg_isready -q -U "$POSTGRES_USER"' || die "$db did not come up; see docker logs $cid"

# The bootstrap role and database exist already; any other error is real.
in_db "$cid" 'psql -q -U "$POSTGRES_USER" -d postgres' <"$dump" >/dev/null 2>"$dump.log" || true
if grep ERROR "$dump.log" | grep -v 'already exists'; then
  die "restore errors above (full log $dump.log); apps stay stopped"
fi

dc up -d
echo "==> $stack on $(in_db "$cid" 'psql -U "$POSTGRES_USER" -d postgres -tAc "show server_version"'); old data in $src.pg$old"
