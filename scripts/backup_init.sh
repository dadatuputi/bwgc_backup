#! /bin/sh

LOG=/var/log/backup.log

# If BACKUP is set, put the backup script in crontab

# Prints why a cron schedule is unusable, or nothing and succeeds.
schedule_error() {
  if [ -z "$1" ]; then
    echo "is empty"
  elif [ "$(printf '%s' "$1" | wc -l)" -ne 0 ]; then
    echo "contains a newline"
  elif [ "$(printf '%s' "$1" | wc -w)" -ne 5 ]; then
    echo "needs exactly 5 fields, got: $1"
  else
    case "$1" in
      *[!0-9A-Za-z*,/\ ---]*) echo "has unexpected characters: $1" ;;
      *) return 0 ;;
    esac
  fi
  return 1
}

if [ -n "$BACKUP" ]; then
  # Validate BACKUP_SCHEDULE before appending it to the crontab.
  #
  # Two reasons. This is a plain append, so a value containing a newline
  # injects arbitrary crontab lines. And a malformed expression produces a line
  # cron silently ignores, which is the failure mode that lets backups stop
  # without anyone noticing -- one deployment ran eight months that way.
  if ! ERR=$(schedule_error "$BACKUP_SCHEDULE"); then
    printf "ERROR: BACKUP_SCHEDULE %s; refusing to start\n" "$ERR" | tee -a $LOG >&2
    exit 1
  fi

  sed -i "/ash \\/backup\\.sh /d" /etc/crontabs/root
  printf "Removing any existing crontab entries for backup.sh\n" >> $LOG
  echo "$BACKUP_SCHEDULE ash /backup.sh $BACKUP" >> /etc/crontabs/root
  printf "Adding backup.sh crontab entry (%b)\n" "$BACKUP_SCHEDULE" >> $LOG
  # Weekly status check: is the host OS milestone still supported, and has a
  # backup actually run recently? Both fail silently by default, which is why
  # they are checked rather than assumed.
  CHECK_SCHEDULE="${CHECK_SCHEDULE:-0 6 * * 1}"
  if [ "$CHECK_SCHEDULE" = "disabled" ]; then
    :
  elif ERR=$(schedule_error "$CHECK_SCHEDULE"); then
    sed -i "/ash \\/backup\\.sh check/d" /etc/crontabs/root
    echo "$CHECK_SCHEDULE ash /backup.sh check" >> /etc/crontabs/root
    printf "Adding status check crontab entry (%b)\n" "$CHECK_SCHEDULE" >> $LOG
  else
    printf "ERROR: CHECK_SCHEDULE %s; the weekly status check is not scheduled\n" "$ERR" | tee -a $LOG >&2
  fi

  printf "Starting the cron daemon\n" >> $LOG

  crond -f -d 8 &
  CROND=$!
  trap 'kill -TERM "$CROND" 2>/dev/null; wait "$CROND"; exit 0' TERM INT
  wait "$CROND"
  STATUS=$?
  printf "The cron daemon exited (status %s); stopping the container\n" "$STATUS" >> $LOG
  exit "$STATUS"

else
  printf "Backup is not configured, exiting\n" >> $LOG
fi

