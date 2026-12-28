#!/bin/sh

. "$(dirname "$0")/config.sh"

set -eu

download_command_bin="${DOWNLOAD_COMMAND%% *}"
evict_command_bin="${EVICT_COMMAND%% *}"

require_command borg
require_command find
require_command "$download_command_bin"
require_command "$evict_command_bin"

# Exit status of this script if all folders were processed, but Borg reported warnings
EXIT_WARNING=3

# Borg exit codes: 0 = success, 1 and 100-125 = warning, everything else = error.
# (126 and 127 come from the shell if Borg can't be started.)
is_borg_warning() {
	[ "$1" -eq 1 ] || { [ "$1" -ge 100 ] && [ "$1" -le 125 ]; }
}

# Check the repository first, so that a wrong passphrase, an unreachable host or a
# locked repository is noticed before downloading anything.
printInfo "Checking Borg repository"
borg_status=0
borg info "$BORG_REPO" >/dev/null || borg_status=$?
if [ "$borg_status" -ne 0 ] && ! is_borg_warning "$borg_status"; then
	printError "Cannot access the Borg repository (Borg exit code $borg_status)"
	exit 1
fi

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

	if is_borg_warning "$borg_status"; then
		printError "Backup of '$target_name' finished with warnings (Borg exit code $borg_status)"
		return "$EXIT_WARNING"
	elif [ "$borg_status" -ge 128 ]; then
		printError "Backup of '$target_name' was interrupted"
		exit "$borg_status"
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

# A folder with warnings or errors doesn't stop the others, but makes the script exit
# with a non-zero status (errors take precedence over warnings).
printf '%s\n' "$ICLOUD_BACKUP_DIRS" | {
# Borg exits with a regular error code on Ctrl-C, so without this trap some shells
# (e.g. bash) would continue with the next folder.
trap 'printError "Backup interrupted"; exit 130' INT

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
	backup_target "$folder_name" "$target_path" || {
		folder_status=$?
		if [ "$exit_status" -ne 1 ]; then
			exit_status=$folder_status
		fi
	}
	evict_target "$target_path"
done

if [ "$exit_status" -eq "$EXIT_WARNING" ]; then
	printError "iCloud Drive Backup finished with warnings"
elif [ "$exit_status" -ne 0 ]; then
	printError "iCloud Drive Backup failed for at least one folder"
fi
exit "$exit_status"
}

printInfo "iCloud Drive Backup Complete"
