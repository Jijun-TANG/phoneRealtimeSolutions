#!/bin/bash
# Copies AskRelay's data from one PostgreSQL to another, then compares the two. The old one is only read. The copy is one
# transaction: all of it is there, or none. From the repository root, with docker running:
#
#   export NEW_DATABASE_URL='postgresql://askrelay.<ref>:<password>@<pooler>:5432/postgres?sslmode=verify-full&sslrootcert=<CA file>'
#   OLD_DATABASE_URL='postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay' bash docs/2026-12-13/supabase/move.sh
#
# (or `move.sh <old> <new>`: the shell then keeps both addresses in its history). Before that: prepare.sql on the new side;
# both relays stopped; the Python relay started once with DATABASE_URL = the new address, which makes the tables; stopped again.
# The new address is the one of the session pooler (port 5432, never 6543): the direct one is IPv6 only, and a container of
# Docker Desktop reaches no IPv6 address even where the Mac does.
set -eo pipefail
cd "$(dirname "$0")"
OLD=${1:-${OLD_DATABASE_URL:?is the address to copy from}} NEW=${2:-${NEW_DATABASE_URL:?is the address to copy to}}

stop() { echo "move.sh: $1" >&2; exit 1; }

# on <address> psql|pg_dump [options]: runs it from the image of docker-compose.yml, because a Mac has neither. The address
# goes in through the environment: no password on a command line. 127.0.0.1 is the Mac, which a container calls otherwise.
on() {
  local url=$1 ca mount=(); shift
  ca=$(sed -n 's/.*[?&]sslrootcert=\([^&]*\).*/\1/p' <<<"$url")
  case $url in
    *@127.0.0.1[:/]* | *@localhost[:/]*) ;;
    *[?\&]sslmode=verify-full*) [ -f "$ca" ] || stop "there is no CA file at '$ca' (sslrootcert)" ;;
    *) stop "an address that is not this Mac must end in ?sslmode=verify-full&sslrootcert=<CA file, from />" ;;
  esac
  [ -z "$ca" ] || mount=(-v "$ca:$ca:ro")
  URL=$(sed -E 's#@(127\.0\.0\.1|localhost)([:/])#@host.docker.internal\2#' <<<"$url") docker run --rm -i -e URL "${mount[@]}" \
    --entrypoint sh pgvector/pgvector:pg17 -c 'exec "$@" "$URL"' sh "$@"
}
ask() { on "$1" psql -qAt -v ON_ERROR_STOP=1 -c "$2" </dev/null; }
check() { on "$1" psql -qAt -v ON_ERROR_STOP=1 -f - <check.sql; }

busy=$(ask "$OLD" "select count(*) from pg_stat_activity
  where datname = current_database() and usename = current_user and pid <> pg_backend_pid()")
# ANYWAY=1: for a pooler that keeps connections open after the relays have stopped. A row written meanwhile still shows below.
[ "$busy" = 0 ] || [ -n "$ANYWAY" ] || stop "$busy other connection(s) to the database to copy from. Stop both relays first."
there=$(check "$NEW") || stop "the database to copy to does not answer, or has no tables yet: start the Python relay on it once."
! grep -qvE '\|0\||^schema_migrations' <<<"$there" || stop "the database to copy to already holds data. Nothing was copied."
[ "$(tail -1 <<<"$there")" = "$(tail -1 <<<"$(check "$OLD")")" ] ||
  stop "the two do not have the same migrations. Start the Python relay of this repository once on each, then try again."

from=$(ask "$OLD" "select current_schema()") to=$(ask "$NEW" "select current_schema()")
# A dump that breaks off ends in a line that is no SQL and no row: the new database then refuses the whole.
{ on "$OLD" pg_dump --data-only --no-owner --schema="$from" \
    --exclude-table="$from.schema_migrations" </dev/null || printf '\nthe dump broke off\n'; } |
  sed "s/^COPY $from\./COPY $to./" | on "$NEW" psql -q -1 -v ON_ERROR_STOP=1 >/dev/null || stop "nothing was copied (see above)."

old=$(check "$OLD") new=$(check "$NEW")
cut -d'|' -f1,2 <<<"$new" | column -t -s'|'
if [ "$old" != "$new" ]; then
  diff <(echo "$old") <(echo "$new") || true
  stop "NOT the same (< old, > new): something wrote meanwhile. Empty the new one (truncate users, auth_codes cascade), run again."
fi
echo "The same rows and checksums on both sides. Now DATABASE_URL in .env, then the Python relay, then the Rust relay."
