# A malformed schedule must be refused at startup rather than producing a
# crontab line cron silently ignores.
for bad in "" "bogus" "0 0 * *" "0 0 * * 6 extra"; do
	OUT=$(BACKUP=local BACKUP_SCHEDULE="$bad" sh /backup_init.sh 2>&1); STATUS=$?
	assert_status "$STATUS" 1 "rejects schedule: '${bad:-<empty>}'"
	assert_contains "$OUT" "ERROR: BACKUP_SCHEDULE" "explains the rejection: '${bad:-<empty>}'"
done

# Newline injection: a second crontab line must not be smuggled in.
OUT=$(BACKUP=local BACKUP_SCHEDULE="$(printf '0 0 * * 6\n* * * * * touch /tmp/pwned')" sh /backup_init.sh 2>&1); STATUS=$?
assert_status "$STATUS" 1 "rejects a schedule containing a newline"
assert_no_file /tmp/pwned "no injected crontab entry ran"

# A bad CHECK_SCHEDULE is reported and skipped, and backups still start.
cp /etc/crontabs/root /tmp/crontab.saved
BACKUP=local BACKUP_SCHEDULE="0 0 * * *" CHECK_SCHEDULE="$(printf '0 6 * * 1\n* * * * * touch /tmp/pwned')" \
	sh /backup_init.sh >/tmp/init.out 2>&1 &
INIT=$!
sleep 1
assert_contains "$(cat /tmp/init.out)" "ERROR: CHECK_SCHEDULE contains a newline" "reports a check schedule containing a newline"
assert_not_contains "$(cat /etc/crontabs/root)" "pwned" "no injected crontab entry from CHECK_SCHEDULE"
assert_contains "$(cat /etc/crontabs/root)" "ash /backup.sh local" "the backup is still scheduled"
kill -TERM "$INIT"; wait "$INIT"
cp /tmp/crontab.saved /etc/crontabs/root
rm -f /tmp/init.out /tmp/crontab.saved

# busybox crond takes day and month names.
cp /etc/crontabs/root /tmp/crontab.saved
BACKUP=local BACKUP_SCHEDULE="0 3 * * sun" CHECK_SCHEDULE="0 6 * jan mon" sh /backup_init.sh >/tmp/init.out 2>&1 &
INIT=$!
sleep 1
assert_contains "$(cat /etc/crontabs/root)" "0 3 * * sun ash /backup.sh local" "a schedule with a day name is accepted"
assert_contains "$(cat /etc/crontabs/root)" "0 6 * jan mon ash /backup.sh check" "a check schedule with names is accepted"
kill -TERM "$INIT" 2>/dev/null; wait "$INIT"
cp /tmp/crontab.saved /etc/crontabs/root
rm -f /tmp/init.out /tmp/crontab.saved
