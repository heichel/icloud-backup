#!/bin/sh

. "$(dirname "$0")/config.sh"

set -eu

download_command_bin="${DOWNLOAD_COMMAND%% *}"
evict_command_bin="${EVICT_COMMAND%% *}"

require_command op
require_command borg
require_command find
require_command "$download_command_bin"
require_command "$evict_command_bin"

printInfo "Starting iCloud Drive Backup"

# For each of the important directories in iCloud Drive, we back them up as follows:
#   1.  Force iCloud to download them using the `brctl` utility (this would happen
#       implicitly when runing Borg, but then Borg detects them as 'changed during
#       backup' and incremental backups won't work properly).
#   2.  Run Borg to back up that directory.
#   3.  Delete the download using the `brctl` utility to free up local disk space
#       and avoid the whole iCloud Drive being cached locally during the backup
#       process.
timestamp=$(date '+%Y-%m-%dT%H-%M-%S')

download_target() {
	target_path="$1"
	printInfo "Downloading $target_path"
	find "$target_path" -type f -exec sh -c '
		command_template="$1"
		file_path="$2"
		eval "$command_template \"\$file_path\""
	' sh "$DOWNLOAD_COMMAND" '{}' ';'
}

backup_target() {
	target_name="$1"
	target_path="$2"

	# Archive names must be unique within the repository, so include the folder.
	# Replace characters that have a special meaning in Borg archive names.
	archive_name="$timestamp-$(printf '%s' "$target_name" | tr '/ :{}' '_____')"

	printInfo "Backing up '$target_name' to archive '$archive_name'"
	borg_status=0
	borg create --stats --show-rc "$BORG_REPO::$archive_name" "$target_path" || borg_status=$?

	# Borg exit codes: 0 = success, 1 and 100-127 = warning (archive was created),
	# 128 and above = interrupted by a signal, everything else = error.
	if [ "$borg_status" -ge 128 ]; then
		printError "Backup of '$target_name' was interrupted"
		exit "$borg_status"
	elif [ "$borg_status" -eq 1 ] || [ "$borg_status" -ge 100 ]; then
		printError "Backup of '$target_name' finished with warnings (Borg exit code $borg_status)"
	elif [ "$borg_status" -ne 0 ]; then
		printError "Backup of '$target_name' failed (Borg exit code $borg_status)"
		return 1
	fi
}

evict_target() {
	target_path="$1"
	printInfo "Evicting local downloads for $target_path"
	find "$target_path" -type f -exec sh -c '
		command_template="$1"
		file_path="$2"
		eval "$command_template \"\$file_path\""
	' sh "$EVICT_COMMAND" '{}' ';'
}

# A failed folder doesn't stop the others, but makes the script exit with an error.
printf '%s\n' "$ICLOUD_BACKUP_DIRS" | {
exit_status=0
while IFS= read -r folder_name || [ -n "$folder_name" ]; do
	if [ -z "$folder_name" ]; then
		continue
	fi

	target_path="$ICLOUD_DRIVE_ROOT/$folder_name"

	if [ ! -e "$target_path" ]; then
		printError "Skipping missing iCloud folder: $target_path"
		continue
	fi

	download_target "$target_path"
	backup_target "$folder_name" "$target_path" || exit_status=1
	evict_target "$target_path"
done
exit "$exit_status"
}

printInfo "iCloud Drive Backup Complete"
