#!/usr/bin/env ash
# shellcheck shell=dash

# vaultwarden backup script for docker
# Copyright (C) 2021 Bradford Law
# Licensed under the terms of MIT

# set -u catches a typo'd variable expanding to nothing in an rm or cp target.
# Optional settings are defaulted below so their absence stays supported.
#
# set -e is intentionally off: "cmd || fallback" and functions returning
# non-zero are ordinary control flow here. Destructive paths check exit codes
# explicitly.
set -u

# Optional settings.
: "${BACKUP_EMAIL_NOTIFY:=false}"
: "${BACKUP_EMAIL_NOTIFY_ON_FAILURE_ONLY:=false}"
: "${BACKUP_EMAIL_TO:=}"
: "${BACKUP_ENV:=false}"
: "${BACKUP_DAYS:=}"
: "${BACKUP_ENCRYPTION_KEY:=}"
: "${BACKUP_RCLONE_CONF:=}"
: "${BACKUP_RCLONE_DEST:=}"
: "${RESTORE_FORCE:=false}"
: "${BACKUP_MAX_AGE_DAYS:=8}"
: "${CHECK_STATE_FILE:=/data/backups/.last-status-alert}"
: "${METADATA_HOST:=metadata.google.internal}"
# Every mail subject starts with this. Unset, it would stop the script under
# set -u at the moment a failure is being reported.
: "${SMTP_FROM_NAME:=Bitwarden}"

LOG=/var/log/backup.log
BACKUP_DIR=/data/backups
MUTTRC=/tmp/muttrc
DOCKER_API_VERSION=${DOCKER_API_VERSION:-1.43}
export DOCKER_API_VERSION

# Bitwarden Email settings - usually provided as environment variables for but may be set below:
# SMTP_HOST=
# SMTP_FROM=
# SMTP_PORT=
# SMTP_SECURITY=
# SMTP_USERNAME=
# SMTP_PASSWORD

# Backup settings - provided as environment variables but may be set below:
# SMTP_FROM_NAME=
# BACKUP_EMAIL_TO=
# BACKUP_EMAIL_NOTIFY_ON_FAILURE_ONLY=

###### Utility Functions #####################################################################

# log
# Args:
#   $1 - MESSAGE: The log message text (string)
#   $2 - LEVEL: Optional log level (INFO|WARNING|ERROR). Defaults to INFO.
# Behavior:
#   Writes the message to stdout (INFO) or stderr (WARNING/ERROR) and
#   appends the same message to the file at $LOG.
# Returns:
#   Always returns 0 (used for side-effect logging).
log() {
  MESSAGE=$1
  LEVEL=${2:-INFO}

  # Build a single-line message and explicitly add newlines when printing
  MSG_PREFIX=$(printf "%s: %s" "$LEVEL" "$MESSAGE")

  case "$LEVEL" in
    ERROR|WARNING)
      # Errors and warnings should be visible on stderr
      printf '%s\n' "$MSG_PREFIX" >&2
      ;;
    *)
      # Informational messages go to stdout
      printf '%s\n' "$MSG_PREFIX"
      ;;
  esac

  printf '%s\n' "$MSG_PREFIX" >> "$LOG"
}

# log_error
# Args:
#   $1 - MESSAGE: The error message text.
# Behavior:
#   Convenience wrapper around log() that emits an ERROR-level message.
# Returns:
#   Same as log() (0) after emitting the message.
log_error() {
  log "$1" "ERROR"
}

###### E-mail Functions ######################################################################

# A .env from before SMTP was required ships BACKUP_EMAIL_NOTIFY=true with every
# SMTP setting commented out. The setup below then reads an unset SMTP_HOST, and
# set -u stops the script before it backs anything up. A notice that cannot be
# sent must not cost the backup it was meant to report on.
if [ "$BACKUP_EMAIL_NOTIFY" = "true" ] && [ -z "${SMTP_HOST:-}" ]; then
  log "BACKUP_EMAIL_NOTIFY is true but SMTP_HOST is not set, so no e-mail will be sent. Set the SMTP settings in .env, or BACKUP_EMAIL_NOTIFY=false." "WARNING"
  BACKUP_EMAIL_NOTIFY=false
fi

# Initialize e-mail if (using e-mail backup OR BACKUP_EMAIL_NOTIFY is set) AND ssmtp has not been configured
if { case ",${1:-}," in *,email,*) true ;; *) false ;; esac || [ "$BACKUP_EMAIL_NOTIFY" = "true" ]; } && [ -n "${SMTP_HOST:-}" ] && [ ! -f "$MUTTRC" ]; then
  # SMTP_SECURITY takes vaultwarden's values. Mutt 2 requires TLS unless told
  # otherwise (ssl_force_tls is on by default), so every mode sets it: "off"
  # could not send at all, and "starttls" must not depend on that default to
  # refuse a server whose STARTTLS was stripped on the way.
  case "${SMTP_SECURITY:-}" in
    force_tls)
      : "${SMTP_PORT:=465}"
      SMTP_PROTO=smtps
      MUTT_TLS="set ssl_force_tls=yes" ;;
    off)
      : "${SMTP_PORT:=25}"
      SMTP_PROTO=smtp
      MUTT_TLS="set ssl_force_tls=no
set ssl_starttls=no" ;;
    *)
      : "${SMTP_PORT:=587}"
      SMTP_PROTO=smtp
      MUTT_TLS="set ssl_force_tls=yes
set ssl_starttls=yes" ;;
  esac
  # A server that takes mail without authentication, such as a local relay,
  # gets no user and no password rather than an empty login.
  if [ -n "${SMTP_USERNAME:-}" ]; then
    SMTP_URL="${SMTP_PROTO}://${SMTP_USERNAME}@${SMTP_HOST}:${SMTP_PORT}"
  else
    SMTP_URL="${SMTP_PROTO}://${SMTP_HOST}:${SMTP_PORT}"
  fi
  {
    printf '%s\n' "$MUTT_TLS"
    printf 'set smtp_url="%s"\n' "$SMTP_URL"
    [ -z "${SMTP_USERNAME:-}" ] || printf 'set smtp_pass="%s"\n' \
      "$(printf '%s' "${SMTP_PASSWORD:-}" | sed 's/[\\"`$]/\\&/g')"
  } >"$MUTTRC"
  log "Finished configuring email."
fi

# email_send
# Args:
#   $1 - SUBJECT: Subject line for the email
#   $2 - BODY: Email body text (can contain newlines and escapes)
#   $3 - ATTACHMENT: Optional path to an attachment file
# Behavior:
#   Sends an email using `mutt` configured via $MUTTRC. On success logs a sent message;
#   on failure logs an ERROR with the mutt output.
# Returns:
#   0 on success (mutt exit 0); 1 on failure.
email_send() {
  SUBJECT=$1
  BODY=$2
  # Optional: the failure and status mails pass no attachment, and a bare $3
  # would stop the script under set -u before anything is sent.
  ATTACHMENT=${3:-}

  if [ -n "$ATTACHMENT" ]; then
    ATTACHMENT="-a $ATTACHMENT --"
  else 
    ATTACHMENT=""
  fi

  if EMAIL_RESULT=$(printf '%b' "$BODY" | EMAIL="$SMTP_FROM_NAME <$SMTP_FROM>" mutt -F "$MUTTRC" -s "$SUBJECT" $ATTACHMENT "$BACKUP_EMAIL_TO" 2>&1); then
    log "$(printf "Sent e-mail (%b) to %b" "$SUBJECT" "$BACKUP_EMAIL_TO")"
  else
    log_error "$(printf "Email error: %b" "$EMAIL_RESULT")"
    return 1
  fi
}



# email_body
# Args:
#   $1 - FILENAME: The backup filename (used to compute instructions for tar/openssl)
# Behavior:
#   Prints an email-friendly body describing how to restore/decrypt the provided backup.
# Returns:
#   Writes the generated body to stdout.
email_body() {
  EXT=${1##*.}
  FILE=${1%%.*}

  # Email body messages
  EMAIL_BODY_TAR="Email backup successful.

To restore, untar in the Bitwarden data directory:
    tar -zxf $FILE.tar.gz"

  EMAIL_BODY_AES="To decrypt an encrypted backup (.aes256), first decrypt using openssl:
    openssl enc -d -aes256 -salt -pbkdf2 -pass pass:<password> -in $FILE.tar.gz.aes256 -out $FILE.tar.gz"


  BODY=$EMAIL_BODY_TAR
  [ "$EXT" = "aes256" ] && BODY="$BODY\n\n $EMAIL_BODY_AES"

  printf '%b' "$BODY"
}

###### Backup Functions ######################################################################


# rclone_init
# Args:
#   None
# Behavior:
#   Installs `rclone` with apk (used only if rclone is missing). Typically a
#   no-op because the Dockerfile installs rclone. Logs installation progress.
# Returns:
#   0 on success; non-zero on failure during installation.
rclone_init() {
  apk add --no-cache rclone || return 1

  log "$(printf "Rclone installed to %b" "$(command -v rclone)")"
}

# rclone_prune
# Args:
#   $1 - DEST: rclone destination (remote:path) the archives were just copied to
# Behavior:
#   Deletes bw_backup_* archives older than BACKUP_DAYS from DEST, the rule
#   applied to the local directory, and leaves every other file alone. With
#   BACKUP_DAYS unset, deletes nothing.
# Returns:
#   0 on success or when there is nothing to prune; non-zero on failure, with
#   the reason printed to stdout.
rclone_prune() {
  DEST=$1

  case "$BACKUP_DAYS" in
    ''|*[!0-9]*)
      # Nothing to go by. make_backup has already warned about BACKUP_DAYS.
      return 0
      ;;
  esac
  # find -mtime +N, used on the local directory, matches files at least N+1
  # days old. --min-age takes the same cutoff, so the remote keeps the same
  # archives as the local directory and the copy never sends back one the
  # prune has removed.
  if ! PRUNE_OUT=$(rclone --config "$BACKUP_RCLONE_CONF" delete --include '/bw_backup_*' --min-age "$((BACKUP_DAYS + 1))d" "$DEST" 2>&1); then
    printf "Could not prune %s:\n  %s" "$DEST" "$PRUNE_OUT"
    return 1
  fi
  return 0
}

# make_backup
# Create backup and prune old backups
# Borrowed heavily from https://github.com/shivpatel/bitwarden_rs-local-backup
# with the addition of backing up:
# * attachments directory
# * sends directory
# * config.json
# * rsa_key* files
# Args:
#   $1 - "noprune" to keep every existing archive (the restore's safety backup)
# Behavior:
#   Creates a compressed tarball of vaultwarden data (attachments, sends, config, rsa_key*, .env if enabled)
#   and a temporary sqlite3 backup. If BACKUP_ENCRYPTION_KEY is set the tarball is encrypted with openssl.
#   The created backup filename is printed to stdout on success.
# Returns:
#   0 on success (filename printed to stdout), non-zero on failure. Side-effects: writes file to $BACKUP_DIR.
make_backup() {
  # use sqlite3 to create backup (avoids corruption if db write in progress)
  SQL_NAME="db.sqlite3"
  if ! SQL_BACKUP_DIR=$(mktemp -d); then
    log_error "Failed to create a temporary directory"
    return 1
  fi
  SQL_BACKUP_NAME=$SQL_BACKUP_DIR/$SQL_NAME
  if ! sqlite3 /data/$SQL_NAME ".backup '$SQL_BACKUP_NAME'"; then
    log_error "Failed to backup SQLite database"
    rm -rf "$SQL_BACKUP_DIR"
    return 1
  fi

  # build a string of files and directories to back up
  cd /
  DATA="data"
  FILES=""
  FILES="$FILES $([ -d "$DATA/attachments" ] && echo $DATA/attachments)"
  FILES="$FILES $([ -d "$DATA/sends" ] && echo $DATA/sends)"
  FILES="$FILES $([ -r "$DATA/config.json" ] && echo $DATA/config.json)"
  FILES="$FILES $({ [ -r "$DATA/rsa_key.der" ] || [ -r "$DATA/rsa_key.pem" ] || [ -r "$DATA/rsa_key.pub.der" ]; } && echo $DATA/rsa_key*)"

  FILES="$FILES $([ -r .env ] && [ "$BACKUP_ENV" = "true" ] && echo .env)"

  # tar up files and encrypt with openssl and encryption key
  mkdir -p "$BACKUP_DIR"
  # Names are second-resolution, and restore_backup writes an emergency backup
  # into this directory before restoring, so a collision would overwrite the
  # archive being restored from. Never overwrite.
  BACKUP_BASE="bw_backup_$(date "+%F-%H%M%S")"
  _suffix=0
  while [ -e "$BACKUP_DIR/$BACKUP_BASE.tar.gz" ] || [ -e "$BACKUP_DIR/$BACKUP_BASE.tar.gz.aes256" ]; do
    _suffix=$((_suffix + 1))
    BACKUP_BASE="bw_backup_$(date "+%F-%H%M%S")-$_suffix"
  done
  BACKUP_FILE=$BACKUP_DIR/"$BACKUP_BASE.tar.gz"

  # If a password is provided, run it through openssl
  if [ -n "$BACKUP_ENCRYPTION_KEY" ]; then
    BACKUP_FILE=$BACKUP_FILE.aes256
  fi

  PARTIAL_FILE="$BACKUP_DIR/.partial-$(basename "$BACKUP_FILE")"
  rm -f "$PARTIAL_FILE"
  find "$BACKUP_DIR" -type f -name '.partial-bw_backup_*' -mtime +0 -exec rm -f {} \;

  if [ -n "$BACKUP_ENCRYPTION_KEY" ]; then
    set -o pipefail
    # -pass env: keeps the key out of argv, which is readable from
    # /proc/<pid>/cmdline, and out of an expansion that would break on a key
    # containing spaces or shell metacharacters.
    if ! BW_KEY="$BACKUP_ENCRYPTION_KEY" tar czf - -C / $FILES -C "$SQL_BACKUP_DIR" "$SQL_NAME" \
        | BW_KEY="$BACKUP_ENCRYPTION_KEY" openssl enc -e -aes256 -salt -pbkdf2 -pass env:BW_KEY -out "$PARTIAL_FILE"; then
      log_error "$(printf "Failed to create encrypted backup")"
      rm -rf "$SQL_BACKUP_DIR" "$PARTIAL_FILE"
      return 1
    fi
    set +o pipefail
  else
    if ! tar czf "$PARTIAL_FILE" -C / $FILES -C $SQL_BACKUP_DIR "$SQL_NAME"; then
      log_error "$(printf "Failed to create tar backup")"
      rm -rf "$SQL_BACKUP_DIR" "$PARTIAL_FILE"
      return 1
    fi
  fi

  if ! mv "$PARTIAL_FILE" "$BACKUP_FILE"; then
    log_error "$(printf "Failed to move the finished archive to %s" "$BACKUP_FILE")"
    rm -rf "$SQL_BACKUP_DIR" "$PARTIAL_FILE"
    return 1
  fi

  rm -rf "$SQL_BACKUP_DIR"

  # rm any backups older than BACKUP_DAYS (only if BACKUP_DAYS is a positive integer)
  case "${1:-}:$BACKUP_DAYS" in
    noprune:*) ;;
    *:|*:*[!0-9]*)
      log "BACKUP_DAYS is not set or not a positive integer; skipping old-backup pruning" "WARNING"
      ;;
    *)
      # -name guards against deleting anything else the operator keeps here.
      find "$BACKUP_DIR" -maxdepth 1 -type f -name 'bw_backup_*' -mtime +"$BACKUP_DAYS" -exec rm -f {} \;
      ;;
  esac

  # Callers use RESULT=$(make_backup), and log() writes INFO to stdout, so
  # anything logged here would be captured as part of the path and passed to
  # rm and cp.
  printf '%s' "$BACKUP_FILE"
  return 0
}


##############################################################################################
# Main Backup 

# backup
# Args:
#   $1 - METHOD: Backup method name (local, email, rclone)
#   $2 - RESULT: Path to the backup file produced by make_backup()
# Behavior:
#   Performs method-specific actions (no-op for local, emails the file for email, rclones the file for rclone).
# Returns:
#   0 on success, non-zero on failure.
backup(){
  METHOD=$1
  RESULT=$2

  case $METHOD in
    local)
      # Nothing additional to do for local backup
      ;;

    email)
      if [ -z "${SMTP_HOST:-}" ]; then
        printf "SMTP_HOST is not set, so the archive cannot be e-mailed"
        return 1
      elif [ -n "$RESULT" ]; then
        FILENAME=$(basename $RESULT)
        BODY=$(email_body $FILENAME)
        if ! email_send "$SMTP_FROM_NAME - $FILENAME" "$BODY" $RESULT; then
          printf "Could not e-mail the archive to %s; see the e-mail error above" "$BACKUP_EMAIL_TO"
          return 1
        fi
      else
        printf "No result file to email"
        return 1
      fi
      ;;

    rclone)
      # Initialize rclone if BACKUP=rclone and $(command -v rclone) is blank
      if [ "$METHOD" = "rclone" ] && [ -z "$(command -v rclone)" ]; then
        rclone_init
      fi

      # Only run if $BACKUP_RCLONE_CONF has been setup
      if [ -s "$BACKUP_RCLONE_CONF" ]; then
        # copy, not sync. sync made each remote an exact mirror of the local
        # directory, so a local directory that was lost or emptied (a rebuilt
        # disk, a move that left the archives behind) deleted every archive on
        # the remote at the next run. copy only adds files. Old archives are
        # removed by rclone_prune, and only after the copy has succeeded.
        #
        # Only archives are copied. The directory also holds the status
        # check's state file.
        #
        # One file at a time: each transfer holds its own upload buffer (48 MiB
        # on Dropbox), and a remote that missed several nights gets all their
        # archives in one run. With rclone's default of four, that can exceed
        # a container memory limit and get rclone killed. The archives are
        # small, so sending them in turn costs next to nothing.
        PUSH_TOTAL_CNT=0
        PUSH_FAILED_CNT=0
        PUSH_ERROR_LOG=""

        if ! REMOTES=$(rclone --config "$BACKUP_RCLONE_CONF" listremotes 2>&1); then
          printf "Could not read the rclone configuration %s:\n  %s" "$BACKUP_RCLONE_CONF" "$REMOTES"
          return 1
        fi
        if [ -z "$REMOTES" ]; then
          printf "No remotes are configured in %s" "$BACKUP_RCLONE_CONF"
          return 1
        fi

        # One remote per line. rclone allows spaces in a remote name, so the
        # list cannot be word-split. The here-document keeps the loop in this
        # shell; a pipe would run it in a subshell and lose the counters.
        while IFS= read -r REMOTE
        do
          [ -n "$REMOTE" ] || continue
          PUSH_TOTAL_CNT=$(($PUSH_TOTAL_CNT + 1))
          DEST="$REMOTE$BACKUP_RCLONE_DEST"
          if ! PUSH_LOG_ITEM="$(rclone --config "$BACKUP_RCLONE_CONF" copy --transfers 1 --include '/bw_backup_*' "$BACKUP_DIR" "$DEST" 2>&1)"; then
            PUSH_ERROR_LOG="${PUSH_ERROR_LOG}Copy log with ${REMOTE}\n==========\n${PUSH_LOG_ITEM}\n==========\n\n"
            PUSH_FAILED_CNT=$(($PUSH_FAILED_CNT + 1))
            continue
          fi
          # The archive is on the remote by now, so a failed prune is reported
          # but does not fail the backup.
          if ! PRUNE_ERROR=$(rclone_prune "$DEST"); then
            log "$PRUNE_ERROR" "WARNING"
          fi
        done <<EOF
$REMOTES
EOF

        if [ $PUSH_FAILED_CNT -ne 0 ]; then
          printf "Failed to copy to ${PUSH_FAILED_CNT} of ${PUSH_TOTAL_CNT} remotes:\n  %b" "$PUSH_ERROR_LOG"
          return 1
        fi
      else
        printf "Configuration file not found at $BACKUP_RCLONE_CONF"
        return 1
      fi
      ;;
  esac

  return 0
}

###### Restore ###############################################################################

# stop_bitwarden
# Args:
#   None
# Behavior:
#   Attempts to stop the `bitwarden` Docker container using `docker stop`.
# Returns:
#   0 on success; non-zero if container could not be stopped.
stop_bitwarden() {
  log "$(printf "Stopping vaultwarden container...")"
  if ! docker stop bitwarden > /dev/null; then
    log "$(printf "Could not stop bitwarden container. Restoration may fail if database is in use.")" "WARNING"
    return 1
  fi
  return 0
}

# start_bitwarden
# Args:
#   None
# Behavior:
#   Attempts to start the `bitwarden` Docker container using `docker start`.
# Returns:
#   0 on success; non-zero if the container failed to start.
start_bitwarden() {
  log "$(printf "Starting vaultwarden container...")"
  if ! docker start bitwarden > /dev/null; then
    log "$(printf "Could not start bitwarden container. You may need to start it manually")" "WARNING"
    return 1
  fi
  return 0
}

# restore_backup
# Args:
#   $1 - BACKUP_FILE: Path to the backup archive to restore (may be encrypted with .aes256)
# Behavior:
#   Creates an emergency backup of current data, decrypts (if necessary) and extracts the provided
#   backup into a temporary directory, stops the running container, restores DB and data files,
#   and restarts the container if it was stopped. Writes progress and errors to the log.
# Returns:
#   Exits with non-zero on fatal errors; returns 0 on successful completion.
restore_backup() {
  BACKUP_FILE=$1
  
  if [ ! -f "$BACKUP_FILE" ]; then
    log_error "$(printf "Error: Backup file %s not found" "$BACKUP_FILE")"
    exit 1
  fi
  
  # Establish the precondition before doing any work, so an abort here changes
  # nothing. The emergency backup below opens the live database with sqlite3,
  # which checkpoints away its -wal and -shm sidecars, and writes an archive.
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    if [ "$RESTORE_FORCE" != "true" ]; then
      log_error "This container cannot reach the Docker daemon, so it cannot confirm the vaultwarden container is stopped."
      log_error "Restore overwrites /data/db.sqlite3 in place. Doing that while vaultwarden holds it open risks losing writes or corrupting the vault."
      log_error "Nothing has been changed."
      log_error ""
      log_error "Stop the vault yourself and retry:"
      log_error "    docker-compose stop bitwarden"
      log_error "    docker exec -it backup backup restore $BACKUP_FILE"
      log_error "    docker-compose start bitwarden"
      log_error ""
      log_error "If it is already stopped, set RESTORE_FORCE=true to proceed."
      exit 1
    fi
    log "RESTORE_FORCE=true and the Docker daemon is unreachable: proceeding on the operator's assurance that the vault is stopped." "WARNING"
  fi

  # Create backup using existing local backup function
  log "Creating backup of current state before restoration..."

  EMERGENCY_BACKUP=$(make_backup noprune)
  BACKUP_EXIT_CODE=$?

  if [ $BACKUP_EXIT_CODE -ne 0 ]; then
    log_error "Safety backup failed! Exiting."
    exit $BACKUP_EXIT_CODE
  fi

  log "$(printf "Attempting to restore from %s" "$BACKUP_FILE")"
  
  # Create a temporary directory for extraction
  RESTORE_TMP_DIR=$(mktemp -d)
  
  # Check if this is an encrypted backup
  if [ "${BACKUP_FILE%.aes256}" != "$BACKUP_FILE" ]; then
    log "Detected encrypted backup file."
    
    # Check for decryption key in environment variables first
    if [ -n "$BACKUP_ENCRYPTION_KEY" ]; then
      DECRYPT_KEY="$BACKUP_ENCRYPTION_KEY"
      log "Using encryption key from environment variable."
    else
      # No key in environment, try interactive prompt
      if [ -t 0 ]; then
        printf "Enter decryption key: "
        stty -echo
        read -r DECRYPT_KEY
        stty echo
        echo # Add newline after password input
        
        # Verify key was entered
        if [ -z "$DECRYPT_KEY" ]; then
          printf "Error: No decryption key provided.\n" >&2
          rm -rf "$RESTORE_TMP_DIR"
          exit 1
        fi
      else
        log_error "No decryption key available. Cannot prompt in non-interactive mode. Please provide the key via BACKUP_ENCRYPTION_KEY environment variable."
        rm -rf "$RESTORE_TMP_DIR"
        exit 1
      fi
    fi
    
    # Decrypt and extract
    log "$(printf "Decrypting backup file %s..." "$BACKUP_FILE")"
    set -o pipefail
    if ! BW_KEY="$DECRYPT_KEY" openssl enc -d -aes256 -salt -pbkdf2 -pass env:BW_KEY -in "$BACKUP_FILE" | tar xzf - -C "$RESTORE_TMP_DIR"; then
      log_error "Failed to decrypt or extract the backup file. Exiting"
      rm -rf "$RESTORE_TMP_DIR"
      exit 1
    fi
    set +o pipefail
  else
    # Extract unencrypted backup
    log "$(printf "Extracting backup file...")"
    if ! tar xzf "$BACKUP_FILE" -C "$RESTORE_TMP_DIR"; then
      log_error "Failed to extract the backup file. Exiting"
      rm -rf "$RESTORE_TMP_DIR"
      exit 1
    fi
  fi
  
  
  if [ ! -f "$RESTORE_TMP_DIR/db.sqlite3" ]; then
    log_error "Could not find database in backup."
    rm -rf "$RESTORE_TMP_DIR"
    exit 1
  fi

  # Stop the vault before restoring. Restore overwrites /data/db.sqlite3 in
  # place, and doing that while vaultwarden holds it open risks losing writes or
  # corrupting the database, so failure to stop it aborts.
  #
  # RESTORE_FORCE=true covers the operator having stopped it from the host,
  # which this container cannot observe without the Docker socket.
  BITWARDEN_STOPPED=0
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    if stop_bitwarden; then
      BITWARDEN_STOPPED=1
    elif [ "$RESTORE_FORCE" != "true" ]; then
      # The daemon is reachable and still refused. That is a real failure, not
      # a missing socket, so abort rather than overwrite a possibly live vault.
      log_error "The Docker daemon is reachable but the vaultwarden container could not be stopped."
      log_error "Abandoning the restore rather than overwriting a database that may still be open."
      log_error "The emergency backup taken a moment ago is at: $EMERGENCY_BACKUP"
      rm -rf "$RESTORE_TMP_DIR"
      exit 1
    else
      log "RESTORE_FORCE=true: proceeding although the container could not be stopped." "WARNING"
    fi
  fi
  
  # Restore the SQLite database
  log "Restoring database..."
  rm -f "/data/db.sqlite3"

  # Remove the sidecars belonging to the database being replaced. They pair a
  # restored database with another database's journal, which SQLite may refuse
  # to open or may use to replay stale frames over it. The archive holds none:
  # sqlite3 .backup produces a single consistent file.
  for sidecar in /data/db.sqlite3-wal /data/db.sqlite3-shm /data/db.sqlite3-journal; do
    if [ -e "$sidecar" ]; then
      rm -f "$sidecar" && log "$(printf "Removed stale %s from the previous database" "$sidecar")"
    fi
  done

  if ! cp "$RESTORE_TMP_DIR/db.sqlite3" "/data/db.sqlite3"; then
    log_error "Failed to restore database; the vault is left stopped. The emergency backup is at $EMERGENCY_BACKUP"
    rm -rf "$RESTORE_TMP_DIR"
    exit 1
  fi
  log "Database restored successfully."
  chmod 644 "/data/db.sqlite3" || true

  # Restore other files and directories

  log "Restoring data files..."
  RESTORE_FAILURE=$(printf "Because the database has been restored, you may need to manually restore the emergency backup at %s." "$EMERGENCY_BACKUP")

  # Restore attachments
  if [ -d "$RESTORE_TMP_DIR/data/attachments" ]; then
    if [ -d "/data/attachments" ]; then
      rm -rf "/data/attachments"
    fi
    cp -r "$RESTORE_TMP_DIR/data/attachments" "/data/" || log "$(printf "Failed to restore attachments. %s" "$RESTORE_FAILURE")" "WARNING"
  fi
  
  # Restore sends
  if [ -d "$RESTORE_TMP_DIR/data/sends" ]; then
    if [ -d "/data/sends" ]; then
      rm -rf "/data/sends"
    fi
    cp -r "$RESTORE_TMP_DIR/data/sends" "/data/" || log "$(printf "Failed to restore sends. %s" "$RESTORE_FAILURE")" "WARNING"
  fi
  
  # Restore config.json
  if [ -f "$RESTORE_TMP_DIR/data/config.json" ]; then
    if [ -f "/data/config.json" ]; then
      rm -f "/data/config.json"
    fi
    cp "$RESTORE_TMP_DIR/data/config.json" "/data/" || log "$(printf "Failed to restore config.json. %s" "$RESTORE_FAILURE")" "WARNING"
  fi
  
  # Restore RSA keys
  if [ -d "$RESTORE_TMP_DIR/data" ]; then
    # Use find instead of bash glob expansion
    find "$RESTORE_TMP_DIR/data" -name "rsa_key*" -type f | while read -r key_file; do
      if [ -f "$key_file" ]; then
        KEY_FILENAME=$(basename "$key_file")
        if [ -f "/data/$KEY_FILENAME" ]; then
          rm -f "/data/$KEY_FILENAME"
        fi
        cp "$key_file" "/data/" || log "$(printf "Failed to restore %s. %s" "$KEY_FILENAME" "$RESTORE_FAILURE")" "WARNING"
      fi
    done
  fi
    
  # Restore .env file if it was backed up
  if [ -f "$RESTORE_TMP_DIR/.env" ] && [ "$BACKUP_ENV" = "true" ]; then
    # Copy to a location that's accessible but won't cause conflicts
    FILENAME=".env.restored"
    REF_LOCATION=$(printf "/data/%b" "$FILENAME")
    cp "$RESTORE_TMP_DIR/.env" "$REF_LOCATION" || log "$(printf "Failed to copy .env to %s" "$REF_LOCATION")" "WARNING"
    
    # Print detailed instructions for the user
    INSTRUCTIONS="
    ---------------------------------------------------------------------------------
    IMPORTANT: .ENV FILE NOTICE
    ---------------------------------------------------------------------------------
    
    The .env file cannot be automatically restored while Docker Compose is running.
    A copy of the restored .env file has been placed at:
      bitwarden/$FILENAME
    
    To complete the restoration process manually:
    
    1. Review the differences between your current .env and the restored version:
       diff .env bitwarden/$FILENAME
    
    2. To fully apply the restored .env:
       a. Stop all services: docker-compose down
       b. Replace your .env file: cp bitwarden/$FILENAME .env
       c. Restart services: docker-compose up -d
    
    NOTE: Only do this if you want to completely replace your current environment settings!
    ---------------------------------------------------------------------------------"
    
    log "$INSTRUCTIONS"
  fi
  
  # Clean up
  rm -rf "$RESTORE_TMP_DIR"
  
  # Restart bitwarden container if we stopped it
  if [ "$BITWARDEN_STOPPED" -eq 1 ] && command -v docker >/dev/null 2>&1; then
    start_bitwarden
  fi
  
  log "Restore completed"
}

###### Main Execution ########################################################################

###### Status Checks #########################################################################

# metadata
# Args:
#   $1 - path under computeMetadata/v1/
# Behavior:
#   Queries the GCE metadata server. Returns empty on any failure, including
#   when running somewhere that is not GCE.
metadata() {
  curl -sf -m 5 -H "Metadata-Flavor: Google" \
    "${METADATA_URL:-http://$METADATA_HOST/computeMetadata/v1}/$1" 2>/dev/null
}

gce_token() {
  metadata "instance/service-accounts/default/token" \
    | sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p'
}

COMPUTE_API=${COMPUTE_API:-https://compute.googleapis.com/compute/v1}

# cos_family_status
# Args:
#   $1 - milestone number
# Behavior:
#   Reports whether cos-<milestone>-lts still resolves. Google removes the
#   family pointer at end of support, so a 404 is the end-of-life signal.
#   Individual images are marked deprecated as newer builds supersede them
#   inside a healthy family, which is why this asks about the family and not
#   about an image.
# Returns:
#   Prints the HTTP status code.
cos_family_status() {
  _tok=$(gce_token)
  [ -n "$_tok" ] || { printf '000'; return 1; }
  curl -s -m 8 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $_tok" \
    "$COMPUTE_API/projects/cos-cloud/global/images/family/cos-$1-lts" 2>/dev/null
}

# cos_family_latest
#   Prints "<image name> <creation epoch>" for the newest build in cos-<m>-lts.
cos_family_latest() {
  _tok=$(gce_token)
  [ -n "$_tok" ] || return 1
  _json=$(curl -sf -m 8 -H "Authorization: Bearer $_tok" \
    "$COMPUTE_API/projects/cos-cloud/global/images/family/cos-$1-lts" 2>/dev/null | tr ',{}' '\n\n\n')
  _name=$(printf '%s\n' "$_json" | sed -n 's/^ *"name" *: *"\([^"]*\)".*/\1/p' | head -1)
  _ts=$(printf '%s\n' "$_json" | sed -n 's/^ *"creationTimestamp" *: *"\([^"]*\)".*/\1/p' | head -1)
  # Only the date matters, so the UTC offset is ignored.
  _epoch=$(date -u -D '%Y-%m-%dT%H:%M:%S' -d "$(printf '%s' "$_ts" | cut -c1-19)" +%s 2>/dev/null) || return 1
  [ -n "$_name" ] || return 1
  printf '%s %s' "$_name" "$_epoch"
}

# check_status
# Behavior:
#   Two checks that share one report: whether the host OS milestone is still
#   supported, and whether a recent backup exists. Both are failures that are
#   invisible by default -- an unsupported milestone stops receiving patches
#   silently, and cron discards the output of a backup that never runs.
#   Sends at most one e-mail per distinct problem, tracked in CHECK_STATE_FILE.
# Returns:
#   0 when everything is healthy, 1 when something needs attention.
check_status() {
  PROBLEMS=""
  REPORT=""

  # --- host OS milestone ---
  IMAGE=$(metadata "instance/image")
  MILESTONE=$(printf '%s' "$IMAGE" | sed -n 's/.*cos-\(stable-\)\?\([0-9][0-9]*\)-.*/\2/p')

  if [ -z "$MILESTONE" ]; then
    log "Not running on a GCE Container-Optimized OS instance, or metadata is unavailable; skipping the OS check."
  else
    CODE=$(cos_family_status "$MILESTONE")
    case "$CODE" in
      404)
        PROBLEMS="$PROBLEMS os-eol"
        REPORT="$REPORT$(printf 'Container-Optimized OS milestone %s is no longer supported.\n\nThe image family cos-%s-lts has been withdrawn, so this host receives no\nfurther security patches for the OS, the kernel, containerd or Docker, and\nthe in-milestone update timer will correctly find nothing forever.\n\nUpgrading means building a new instance:\n\n    ./utilities/upgrade-cos.sh --instance <name> --zone <zone>\n' "$MILESTONE" "$MILESTONE")

"
        ;;
      200)
        log "$(printf "Host OS milestone %s is still supported." "$MILESTONE")"
        ;;
      *)
        log "$(printf "Could not determine support status for milestone %s (HTTP %s); skipping." "$MILESTONE" "$CODE")" "WARNING"
        ;;
    esac

    # Look for newer LTS milestones. Steps of 4 match Google's numbering.
    NEWER=""
    _m=$((MILESTONE + 4))
    _tries=0
    while [ $_tries -lt 8 ]; do
      [ "$(cos_family_status "$_m")" = "200" ] && NEWER="$_m"
      _m=$((_m + 4))
      _tries=$((_tries + 1))
    done
    if [ -n "$NEWER" ] && [ "$NEWER" != "$MILESTONE" ]; then
      REPORT="$REPORT$(printf 'A newer LTS milestone is available: cos-%s-lts (currently on %s).\n' "$NEWER" "$MILESTONE")

"
      case "$PROBLEMS" in *os-eol*) ;; *) PROBLEMS="$PROBLEMS os-newer-$NEWER" ;; esac
    fi

    # A host that applies updates restarts into them, so one that has not
    # restarted since a build older than a week is not getting them.
    LATEST=$(cos_family_latest "$MILESTONE")
    if [ -n "$LATEST" ]; then
      L_NAME=${LATEST% *}; L_EPOCH=${LATEST#* }
      NOW=$(date +%s)
      BOOT=$((NOW - $(cut -d. -f1 "${PROC_UPTIME:-/proc/uptime}")))
      L_DAYS=$(( (NOW - L_EPOCH) / 86400 ))
      if [ "$BOOT" -lt "$L_EPOCH" ] && [ "$L_DAYS" -ge 7 ]; then
        PROBLEMS="$PROBLEMS os-updates-stalled"
        REPORT="$REPORT$(printf 'OS updates are not reaching this host.\n\nThe newest cos-%s-lts build, %s, came out %s days ago, but this host has\nnot restarted since before then, so it still runs an older build without its\nkernel, containerd or Docker patches.\n\nThe current setup downloads updates and restarts into them through\ncos-update-reboot.timer. If this host predates that timer, add it with\n./utilities/install-cos-update-reboot.sh.\n' "$MILESTONE" "$L_NAME" "$L_DAYS")
"
        # Milestone 117 and later only apply OS updates when this key says so.
        if [ "$MILESTONE" -ge 117 ]; then
          POLICY=$(metadata "instance/attributes/cos-update-strategy")
          [ -n "$POLICY" ] || POLICY=$(metadata "project/attributes/cos-update-strategy")
          if [ "$POLICY" != "update_enabled" ]; then
            REPORT="$REPORT$(printf '\ncos-update-strategy is %s. Set it so updates do not depend on the timer, from Cloud Shell:\n\n    gcloud compute instances add-metadata <name> --zone <zone> --metadata cos-update-strategy=update_enabled\n' "${POLICY:-unset}")
"
          fi
        fi
        REPORT="$REPORT
"
      else
        log "$(printf "OS updates are arriving: newest build %s is %s days old, and the host restarted since or it is under 7." "$L_NAME" "$L_DAYS")"
      fi
    else
      log "Could not look up the newest build for this milestone; skipping the OS update check." "WARNING"
    fi
  fi

  # --- backup freshness ---
  NEWEST=$(ls -t /data/backups/bw_backup_* 2>/dev/null | head -1)
  if [ -z "$NEWEST" ]; then
    PROBLEMS="$PROBLEMS no-backups"
    REPORT="$REPORT$(printf 'There are no backups at all in /data/backups.\n\n')"
  elif [ -n "$(find "$NEWEST" -mtime +"$BACKUP_MAX_AGE_DAYS" 2>/dev/null)" ]; then
    PROBLEMS="$PROBLEMS stale-backup"
    REPORT="$REPORT$(printf 'The newest backup is older than %s days.\n\n  %s\n\nScheduled backups appear to have stopped. cron discards script output, so\nthis fails silently: check "docker logs backup" and run a backup by hand:\n\n    docker exec backup ash /backup.sh %s\n\n' "$BACKUP_MAX_AGE_DAYS" "$NEWEST" "${BACKUP:-local}")"
  else
    log "$(printf "Newest backup is within %s days: %s" "$BACKUP_MAX_AGE_DAYS" "$(basename "$NEWEST")")"
  fi

  # --- report ---
  if [ -z "$PROBLEMS" ]; then
    log "Status check passed: OS milestone supported, backups current."
    rm -f "$CHECK_STATE_FILE"
    return 0
  fi

  printf '%s\n' "$REPORT" >&2

  # Alert once per distinct set of problems, so a persistent condition does not
  # mail every week until it is fixed.
  LAST=$(cat "$CHECK_STATE_FILE" 2>/dev/null || true)
  if [ "$LAST" = "$PROBLEMS" ]; then
    log "Same problems as the last check; not sending another e-mail."
  elif [ "$BACKUP_EMAIL_NOTIFY" = "true" ]; then
    if email_send "${SMTP_FROM_NAME:-Bitwarden} - action needed" "$REPORT"; then
      printf '%s' "$PROBLEMS" > "$CHECK_STATE_FILE" 2>/dev/null || true
      log "Alert sent."
    else
      log "The alert could not be sent; the next check will try again." "WARNING"
    fi
  else
    log "BACKUP_EMAIL_NOTIFY is not true, so no e-mail was sent." "WARNING"
  fi
  return 1
}

USAGE=$(printf "Usage: $0 {local,email,rclone|restore <backup_file>|check}\n")
VALID="local email rclone"

# ${1:-} throughout: with set -u a bare $1 is fatal when the script is
# invoked with no arguments, which is exactly when it should print usage.
case "${1:-}" in
  check)
    check_status
    exit $?
    ;;
  restore)
    if [ -z "${2:-}" ]; then
      log_error "No backup file specified."
      printf '%b\n' "$USAGE" >&2
      exit 1
    fi
    restore_backup "${2:-}"
    ;;
  *)
    # Check for extraneous arguments
    if [ -n "${2:-}" ]; then
      log_error "Error: Unexpected argument '${2:-}'. Only one backup method argument is allowed."
      printf '%b\n' "$USAGE" >&2
      exit 1
    fi
    
    # validate backup methods - fail fast
    METHODS=$(printf "%s" "${1:-}" | tr ',' ' ')
    if [ -z "$(printf '%s' "$METHODS" | tr -d ' ')" ]; then
      log_error "Error: no backup method given."
      printf '%b\n' "$USAGE" >&2
      exit 1
    fi
    for METHOD in $METHODS; do
      case " $VALID " in *" $METHOD "*) continue ;; esac
      ERROR=$(printf "Invalid backup method '%s'; backup failed\n" "$METHOD")
      log_error "$ERROR"
      printf '%b\n' "$USAGE" >&2
      if [ "$BACKUP_EMAIL_NOTIFY" = "true" ]; then
        email_send "$SMTP_FROM_NAME - Backup Failed" "$ERROR"
      fi
      exit 1
    done

    # create backup file
    # capture result (filename) AND the exit code separately
    # send notification & exit if backup failed
    RESULT=$(make_backup)
    BACKUP_EXIT_CODE=$?
    if [ $BACKUP_EXIT_CODE -eq 0 ]; then
      log "$(printf "Created backup at: %s" "$RESULT")"
    else
      ERROR="Backup creation failed. Check the logs for additional details."
      log_error "$ERROR"
      if [ "$BACKUP_EMAIL_NOTIFY" = "true" ]; then
        email_send "$SMTP_FROM_NAME - Backup Failed" "$ERROR"
      fi
      exit 1
    fi
    
    SUCCESSFUL_BACKUPS=""
    for METHOD in $METHODS; do
      log "$(printf "Performing '%s' backup..." "$METHOD")"

      # We pass the exit code to backup function
      if ERROR=$(backup "$METHOD" "$RESULT"); then
        SUCCESSFUL_BACKUPS="$SUCCESSFUL_BACKUPS $METHOD"
        log "$(printf "Backup to %b completed" "$METHOD")"
      else
        ERROR="$(printf "Backup via %b failed: %b" "$METHOD" "$ERROR")"
        log_error "$ERROR"
        if [ "$BACKUP_EMAIL_NOTIFY" = "true" ]; then
          email_send "$SMTP_FROM_NAME - $METHOD Backup Failed" "$ERROR"
        fi
      fi
    done

    if [ -n "$SUCCESSFUL_BACKUPS" ]; then
      if [ "$BACKUP_EMAIL_NOTIFY" = "true" ] && [ "$BACKUP_EMAIL_NOTIFY_ON_FAILURE_ONLY" != "true" ]; then
        # A notice, not a delivery: the archive is not attached. The email
        # method has already sent it, with restore instructions, and the
        # other methods put it where they were asked to.
        BODY="Backup completed successfully via: $SUCCESSFUL_BACKUPS\n\nArchive: $RESULT"
        email_send "$SMTP_FROM_NAME - Backup Successful" "$BODY" || true
      fi
    else
      log_error "All backup methods failed."
      exit 1
    fi
    ;;
esac