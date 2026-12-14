#!/bin/bash
# One backup of AskRelay: the database and the photos, each in a file with today's date. From anywhere, docker running:
#
#   bash docs/2026-12-13/supabase/backup.sh [folder]        the folder: ~/askrelay-backups when none is named
#
# A backup that fails never touches one that exists: a file gets its name only once it is whole. The database is restored
# into a new one beside the old (from the root of the repository):
#
#   docker compose exec -T db createdb -U askrelay restored
#   docker compose exec -T db pg_restore -U askrelay -d restored --exit-on-error < ~/askrelay-backups/askrelay-<date>.dump
set -eo pipefail
export PATH=/usr/local/bin:/opt/homebrew/bin:$PATH # a scheduled job knows neither
cd "$(dirname "$0")/../../.."
to=${1:-$HOME/askrelay-backups} day=$(date +%F)
mkdir -p "$to"
trap 'rm -f "$to"/*.part; echo "backup.sh: NO complete backup was made. Is Docker running (docker compose up -d)?" >&2' ERR

docker compose exec -T db pg_dump -U askrelay -Fc askrelay >"$to/askrelay-$day.part"
docker compose exec -T db pg_restore -f /dev/null <"$to/askrelay-$day.part" # read once to its end: a dump that was cut fails
mv "$to/askrelay-$day.part" "$to/askrelay-$day.dump"
docker compose exec -T s3 tar cf - -C /data . | gzip >"$to/photos-$day.part"
mv "$to/photos-$day.part" "$to/photos-$day.tgz"
ls -lh "$to/askrelay-$day.dump" "$to/photos-$day.tgz"
