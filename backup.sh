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
borg_info=$(borg info "$BORG_REPO") || borg_status=$?
if [ "$borg_status" -ne 0 ] && ! is_borg_warning "$borg_status"; then
	printError "Cannot access the Borg repository (Borg exit code $borg_status)"
	exit 1
fi

# The lists of backed-up files are kept inside Borg's cache directory for this repository.
# They are only valid together with Borg's files cache, so they should disappear with it.
borg_cache_dir=$(printf '%s\n' "$borg_info" | sed -n 's/^Cache: //p')
if [ ! -d "$borg_cache_dir" ]; then
	printError "Cannot determine the Borg cache directory"
	exit 1
fi
state_dir="$borg_cache_dir/icloud-backup"
mkdir -p "$state_dir"

# When Borg saves its files cache, it drops all files that are not older than the newest file
# added in that run. A single new file with an old modification time would thus make Borg
# forget (and next time read, i.e. download) most other files. Backing up a marker file from
# the far future along with each folder prevents this: only the marker itself is dropped.
# It has to be backed up first, as Borg also saves the files cache at checkpoints.
marker_file="$state_dir/files-cache-marker"
: >"$marker_file"
touch -t 210001010000 "$marker_file"

printInfo "Starting iCloud Drive Backup"

# For each of the important directories in iCloud Drive, we back them up as follows:
#   1.  Force iCloud to download new and changed files using the `brctl` utility (this
#       would happen implicitly when runing Borg, but then Borg detects them as 'changed
#       during backup' and incremental backups won't work properly).
#   2.  Run Borg to back up that directory. Borg doesn't read files whose modification time
#       and size match its files cache, so unchanged files are not downloaded.
#   3.  Delete the download using the `brctl` utility to free up local disk space
#       and avoid the whole iCloud Drive being cached locally during the backup
#       process.
timestamp=$(date '+%Y-%m-%dT%H-%M-%S')

# Select the state files of a folder. Each folder has its own Borg files cache, because
# Borg forgets files that weren't part of the last 20 backups using the same cache.
select_state() {
	state_key=$(printf '%s' "$1" | cksum | tr ' ' '-')
	borg_files_cache="$borg_cache_dir/files.$state_key"
	state_file="$state_dir/$state_key.files" # files in the last backup
	current_file="$state_dir/$state_key.current"
	pending_file="$state_dir/$state_key.pending"
	log_file="$state_dir/$state_key.log"
}

# Print "<modification time> <size> <path>" for each file, sorted for `comm`.
# Neither `find` nor `stat` cause a file to be downloaded.
list_files() {
	find "$1" -type f -exec /usr/bin/stat -f '%Fm %z %N' '{}' + | LC_ALL=C sort
}

# Returns a non-zero status if the file lists can't be written, e.g. because the disk is full.
download_target() {
	target_path="$1"

	# Without Borg's files cache, Borg is going to read all files
	if [ ! -f "$state_file" ] || [ ! -f "$borg_files_cache" ]; then
		true >"$state_file" || return 1
	fi

	list_files "$target_path" >"$current_file" || return 1
	LC_ALL=C comm -13 "$state_file" "$current_file" >"$pending_file" || return 1
	printInfo "Downloading $(($(wc -l <"$pending_file"))) new or changed of $(($(wc -l <"$current_file"))) files in $target_path"

	while IFS= read -r file_entry; do
		file_path="${file_entry#* }"
		file_path="${file_path#* }"
		eval "$DOWNLOAD_COMMAND \"\$file_path\"" </dev/null || printError "Could not download $file_path"
	done <"$pending_file"

	# List the files again before running Borg: if a file changes from here on, it differs
	# from this list and is downloaded next time.
	list_files "$target_path" >"$current_file"
}

# Remember which files Borg has backed up, except for those that Borg doesn't add to its
# files cache because they changed during the backup (C) or couldn't be read (E).
# `.name.icloud` files are placeholders for evicted files on macOS 13 and older.
save_state() {
	LC_ALL=C awk '
		FILENAME == ARGV[1] {
			if ($0 ~ /^[CE] /) skip[substr($0, 3)] = 1
			next
		}
		{
			path = $0
			sub(/^[^ ]+ [^ ]+ /, "", path)
			gsub(/\/(\.?\/)+/, "/", path) # Borg prints normalized paths
			if (!(path in skip) && path !~ /\/\.[^\/]*\.icloud$/) print
		}
	' "$log_file" "$current_file" >"$state_file.new" && mv "$state_file.new" "$state_file"
}

backup_target() {
	target_name="$1"
	target_path="$2"

	# Archive names must be unique within the repository, so include the folder.
	# Replace characters that have a special meaning in Borg archive names.
	archive_name="$timestamp-$(printf '%s' "$target_name" | tr '/ :{}' '_____')"

	printInfo "Backing up '$target_name' to archive '$archive_name'"
	# The default files cache mode uses the ctime, which changes on every download and evict.
	# Borg's messages (stderr) are shown and also logged for `save_state`. The pipeline would
	# hide Borg's exit code, so it is passed on through file descriptor 4.
	{
		borg_status=$({
			{
				create_status=0
				BORG_FILES_CACHE_SUFFIX="$state_key" borg create --stats --show-rc \
					--files-cache=mtime,size --list --filter=CE \
					"$BORG_REPO::$archive_name" "$marker_file" "$target_path" \
					2>&1 >&3 4>&- || create_status=$?
				echo "$create_status" >&4
			} | (trap '' INT; tee "$log_file" >&2 4>&-)
		} 4>&1)
	} 3>&1
	borg_status="${borg_status:-130}"

	if [ "$borg_status" -eq 0 ] || is_borg_warning "$borg_status"; then
		save_state
	fi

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

	select_state "$target_path"
	if download_target "$target_path"; then
		backup_target "$folder_name" "$target_path" || {
			folder_status=$?
			if [ "$exit_status" -ne 1 ]; then
				exit_status=$folder_status
			fi
		}
	else
		printError "Skipping backup of '$folder_name': cannot write the file lists to $state_dir"
		exit_status=1
	fi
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
