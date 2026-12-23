# The safety backup taken before a restore must not prune the archive being
# restored, however old it is.
reset_data
unset BACKUP_ENCRYPTION_KEY 2>/dev/null || true
sh /backup.sh local >/dev/null 2>&1
ARCHIVE=/data/backups/bw_backup_2000-01-01-000000.tar.gz
mv "$(ls -t /data/backups/bw_backup_* | head -1)" "$ARCHIVE"
touch -d "2000-01-01" "$ARCHIVE" 2>/dev/null || touch -t 200001010000 "$ARCHIVE"
sqlite3 /data/db.sqlite3 "insert into t values(999);"

OUT=$(BACKUP_DAYS=1 RESTORE_FORCE=true sh /backup.sh restore "$ARCHIVE" 2>&1); STATUS=$?
assert_status "$STATUS" 0 "an archive older than BACKUP_DAYS restores"
assert_file "$ARCHIVE" "the archive being restored is kept"
assert_eq "$(sqlite3 /data/db.sqlite3 'select count(*) from t;')" 1 "its content is restored"

# An archive with no database is refused before anything is touched.
reset_data
mkdir -p /tmp/nodb/data
echo x > /tmp/nodb/data/config.json
tar czf /data/backups/bw_backup_nodb.tar.gz -C /tmp/nodb data
BEFORE=$(db_hash)
OUT=$(RESTORE_FORCE=true sh /backup.sh restore /data/backups/bw_backup_nodb.tar.gz 2>&1); STATUS=$?
assert_status "$STATUS" 1 "an archive with no database is refused"
assert_contains "$OUT" "Could not find database in backup" "explains the refusal"
assert_eq "$(db_hash)" "$BEFORE" "the database is untouched"
rm -rf /tmp/nodb
