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

if [ ! -d "$ICLOUD_DRIVE_ROOT" ]; then
	printError "iCloud Drive not found: $ICLOUD_DRIVE_ROOT"
	exit 1
fi

printInfo "Starting iCloud Drive Backup"

# The whole iCloud Drive (or each folder in ICLOUD_BACKUP_DIRS) is backed up as follows:
#   1.  List all files and compare them with the list of the last backup.
#   2.  Split the new and changed files into batches that fit on the local disk. If there is
#       more than one, process all but the last:
#       a.  Force iCloud to download the files using the `brctl` utility (this would happen
#           implicitly when running Borg, but then Borg detects them as 'changed during
#           backup' and incremental backups won't work properly).
#       b.  Run Borg to store them in a temporary archive.
#       c.  Delete the downloads using the `brctl` utility to free up local disk space.
#   3.  Download the remaining files and run Borg to back up everything. Borg doesn't read
#       files whose modification time and size match its files cache, so files that are
#       unchanged or part of a batch are not downloaded again.
#   4.  Delete the remaining downloads and the temporary archives.
# Files that were already stored locally before the backup are not deleted.
# If the script is interrupted, the next run continues after the last finished batch.
timestamp=$(date '+%Y-%m-%dT%H-%M-%S')

# Borg forgets files that weren't part of this many backups (default: 20). Each batch counts
# as a backup, so this has to be larger than the number of batches.
export BORG_FILES_CACHE_TTL=1000

# Smallest automatically chosen batch size
MIN_BATCH_BYTES=268435456

# Select the state files of a folder. Each folder has its own Borg files cache.
select_state() {
	state_key=$(printf '%s' "$1" | cksum | tr ' ' '-')
	borg_files_cache="$borg_cache_dir/files.$state_key"
	state_file="$state_dir/$state_key.files" # files that are already backed up
	current_file="$state_dir/$state_key.current"
	pending_file="$state_dir/$state_key.pending"
	batch_file="$state_dir/$state_key.batch"
	evicted_file="$state_dir/$state_key.evicted" # files that were evicted before the backup
	# Those of them that have been downloaded, but not evicted again. This list is kept if the
	# script is interrupted, so that the next run doesn't mistake them for local files.
	downloads_file="$state_dir/$state_key.downloads"
	paths_file="$state_dir/$state_key.paths"
	log_file="$state_dir/$state_key.log"
	batch_archive_prefix="icloud-batch-$state_key-"
}

# Run `stat` with the given format for all files of a folder, except for iCloud's trash.
# Neither `find` nor `stat` cause a file to be downloaded.
stat_files() {
	find "$1" -name .Trash -prune -o -type f -exec /usr/bin/stat -f "$2" '{}' +
}

# Print "<modification time> <size> <path>" for each file, sorted for `comm`.
list_files() {
	stat_files "$1" '%Fm %z %N' | LC_ALL=C sort
}

# Print the paths from a list created by `list_files`.
list_paths() {
	LC_ALL=C sed 's/^[^ ]* [^ ]* //' "$1"
}

# macOS 13 and older replace an evicted file `name` with a placeholder `.name.icloud`.
# Replace the path of a placeholder with the one of the actual file.
restore_names() {
	LC_ALL=C sed 's,/\.\([^/]*\)\.icloud$,/\1,'
}

# Add all files that are evicted now (see `is_evicted`) to the list of evicted files.
remember_evicted() {
	{
		stat_files "$1" '%f %N' | LC_ALL=C awk '
			int($1 / 1073741824) % 2 == 1 || /\/\.[^\/]*\.icloud$/ { sub(/^[^ ]* /, ""); print }
		' | restore_names
		if [ -f "$evicted_file" ]; then
			cat "$evicted_file"
		fi
	} | LC_ALL=C sort -u >"$evicted_file.new" && mv "$evicted_file.new" "$evicted_file"
}

# Update the lists of all files, of those that have to be downloaded and of evicted ones.
find_pending_files() {
	remember_evicted "$1" || return 1
	list_files "$1" >"$current_file" || return 1
	LC_ALL=C comm -13 "$state_file" "$current_file" >"$pending_file"
}

# Run a command for each path read from stdin.
for_each_path() {
	while IFS= read -r file_path; do
		eval "$1 \"\$file_path\"" </dev/null || [ -z "${2:-}" ] || printError "$2 $file_path"
	done
}

# macOS marks evicted files with the flag SF_DATALESS (0x40000000).
is_evicted() {
	file_flags=$(/usr/bin/stat -f '%f' "$1") && [ "$((file_flags / 1073741824 % 2))" -eq 1 ]
}

# `brctl download` only requests a download. Reading a file waits until it is complete.
wait_for_download() {
	if is_evicted "$1"; then
		cat "$1" >/dev/null
	fi
}

download_files() {
	# Remember what is going to be downloaded
	list_paths "$1" | restore_names | LC_ALL=C sort >"$paths_file" || return 1
	{
		LC_ALL=C comm -12 "$paths_file" "$evicted_file"
		if [ -f "$downloads_file" ]; then
			cat "$downloads_file"
		fi
	} | LC_ALL=C sort -u >"$downloads_file.new" || return 1
	mv "$downloads_file.new" "$downloads_file" || return 1

	list_paths "$1" >"$paths_file" || return 1
	for_each_path "$DOWNLOAD_COMMAND" <"$paths_file"
	for_each_path wait_for_download "Could not download" <"$paths_file"
}

# Evict the files of a list, except for those that were stored locally before the backup.
evict_files() {
	list_paths "$1" | restore_names | LC_ALL=C sed 's/^/0 /' | evict_downloaded
}

# Evict all files of a folder that are stored locally now, but weren't before the backup.
evict_target() {
	printInfo "Evicting downloaded files in $1"
	stat_files "$1" '%f %N' | evict_downloaded
}

# Remove the files of a list from the list of downloads after evicting them.
forget_downloads() {
	list_paths "$1" | restore_names | LC_ALL=C sort |
		LC_ALL=C comm -13 - "$downloads_file" >"$downloads_file.new" &&
		mv "$downloads_file.new" "$downloads_file"
}

# Reads "<flags> <path>" lines from stdin and evicts the files that are stored locally now,
# but weren't before the backup. This doesn't write any files, as the disk might be full.
evict_downloaded() {
	{
		for list in "$evicted_file" "$downloads_file"; do
			if [ -f "$list" ]; then
				LC_ALL=C sed 's/^/was_evicted /' "$list"
			fi
		done
		cat
	} | LC_ALL=C awk '
		{ path = $0; sub(/^[^ ]* /, "", path) }
		$1 == "was_evicted" { was_evicted[path] = 1; next }
		int($1 / 1073741824) % 2 == 0 && path in was_evicted { print path }
	' | for_each_path "$EVICT_COMMAND"
}

# Print the maximum size of a batch in bytes: by default half of the free disk space, as
# macOS and Borg need some space as well.
get_batch_bytes() {
	if [ -n "$ICLOUD_BATCH_SIZE_GB" ]; then
		echo "$ICLOUD_BATCH_SIZE_GB" | awk '{ printf "%.0f\n", $1 * 1073741824 }'
	else
		df -Pk "$1" | awk -v min="$MIN_BATCH_BYTES" '
			NR == 2 { size = $4 * 1024 / 2; printf "%.0f\n", (size > min ? size : min) }'
	fi
}

# Prefix each line of the pending files with its batch number. A file that is larger than a
# batch gets its own one. Borg can't read paths with a carriage return from stdin, so these
# (usually just small `Icon\r` files with folder icons) are left to `backup_target`.
split_into_batches() {
	LC_ALL=C awk -v max="$1" '
		BEGIN { batch = 1 }
		/\r/ { next }
		{
			if (count && size + $2 > max) { batch++; size = 0; count = 0 }
			size += $2; count++
			print batch, $0
		}
	' "$pending_file"
}

describe_files() {
	LC_ALL=C awk '{ size += $2 } END { printf "%d files, %.2f GB\n", NR, size / 1073741824 }' "$1"
}

# Print the files of a list that are now backed up. This excludes files that Borg doesn't add
# to its files cache because they changed during the backup (C) or couldn't be read (E).
# `.name.icloud` files are placeholders for evicted files on macOS 13 and older.
list_backed_up() {
	LC_ALL=C awk '
		FILENAME == ARGV[1] {
			if ($0 ~ /^[CE] /) skip[substr($0, 3)] = 1
			next
		}
		{
			path = $0
			sub(/^[^ ]+ [^ ]+ /, "", path)
			if (!(path in skip) && path !~ /\/\.[^\/]*\.icloud$/) print
		}
	' "$log_file" "$1"
}

# Run `borg create` with the given arguments and set `borg_status` to its exit code.
run_borg_create() {
	# The default files cache mode uses the ctime, which changes on every download and evict.
	# Borg's messages (stderr) are shown and also logged for `list_backed_up`. The pipeline
	# would hide Borg's exit code, so it is passed on through file descriptor 4.
	{
		borg_status=$({
			{
				create_status=0
				BORG_FILES_CACHE_SUFFIX="$state_key" borg create --stats --show-rc \
					--files-cache=mtime,size --list --filter=CE "$@" \
					2>&1 >&3 4>&- || create_status=$?
				echo "$create_status" >&4
			} | (trap '' INT; tee "$log_file" >&2 4>&-)
		} 4>&1)
	} 3>&1
	borg_status="${borg_status:-130}"

	if [ "$borg_status" -ge 128 ]; then
		printError "Backup was interrupted"
		exit "$borg_status"
	fi
}

# Back up all batches except for the last one, which is left to `backup_target`.
backup_batches() {
	# Older versions replace evicted files with placeholders, so that they would be missing
	# in the archive with all files.
	if [ "$(sw_vers -productVersion | cut -d . -f 1)" -lt 14 ]; then
		printInfo "Downloading everything at once, as batches require macOS 14 or newer"
		return 0
	fi

	batch_bytes=$(get_batch_bytes "$1") || return 1
	split_into_batches "$batch_bytes" >"$batch_file.all" || return 1
	batch_count=$(tail -n 1 "$batch_file.all" | cut -d ' ' -f 1)
	batch_number=1

	while [ "$batch_number" -lt "${batch_count:-1}" ]; do
		LC_ALL=C awk -v n="$batch_number" '$1 == n { sub(/^[^ ]* /, ""); print }' \
			"$batch_file.all" >"$batch_file" || return 1
		printInfo "Batch $batch_number of $batch_count: downloading $(describe_files "$batch_file")"
		backup_batch || {
			evict_files "$batch_file"
			return 1
		}
		evict_files "$batch_file"
		forget_downloads "$batch_file" || return 1
		batch_number=$((batch_number + 1))
	done
}

backup_batch() {
	download_files "$batch_file" || return 1
	{ printf '%s\n' "$marker_file" && list_paths "$batch_file"; } >"$paths_file" || return 1

	printInfo "Batch $batch_number of $batch_count: backing up"
	run_borg_create --paths-from-stdin \
		"$BORG_REPO::$batch_archive_prefix$timestamp-$batch_number" <"$paths_file"
	# Files with warnings are tried again when backing up everything
	if [ "$borg_status" -ne 0 ] && ! is_borg_warning "$borg_status"; then
		printError "Batch $batch_number failed (Borg exit code $borg_status)"
		return 1
	fi

	list_backed_up "$batch_file" >"$batch_file.done" &&
		LC_ALL=C sort -u "$state_file" "$batch_file.done" >"$state_file.new" &&
		mv "$state_file.new" "$state_file"
}

# The temporary archives are only needed until there is an archive with all files.
delete_batch_archives() {
	batch_archives=$(borg list --short --glob-archives "$batch_archive_prefix*" "$BORG_REPO") || {
		printError "Could not check for temporary archives"
		return 0
	}
	if [ -n "$batch_archives" ]; then
		printInfo "Deleting temporary archives"
		# The names don't contain spaces or glob characters
		# shellcheck disable=SC2086
		borg delete "$BORG_REPO" $batch_archives ||
			printError "Could not delete the temporary archives $batch_archive_prefix*"
	fi
}

backup_target() {
	target_name="$1"
	target_path="$2"

	rm -f "$evicted_file" # left over from an interrupted run

	# Without Borg's files cache, Borg is going to read all files
	if [ ! -f "$state_file" ] || [ ! -f "$borg_files_cache" ]; then
		true >"$state_file" || return 1
	fi

	printInfo "Scanning $target_path"
	find_pending_files "$target_path" || return 1
	printInfo "New or changed: $(describe_files "$pending_file") (total: $(describe_files "$current_file"))"
	backup_batches "$target_path" || return 1

	# List the files again right before running Borg: if a file changes from here on, it
	# differs from this list and is downloaded next time.
	find_pending_files "$target_path" || return 1
	printInfo "Downloading $(describe_files "$pending_file")"
	download_files "$pending_file" || return 1
	list_files "$target_path" >"$current_file" || return 1

	# Archive names must be unique within the repository, so include the folder.
	# Replace characters that have a special meaning in Borg archive names.
	archive_name="$timestamp-$(printf '%s' "$target_name" | tr '/ :{}' '_____')"

	printInfo "Backing up '$target_name' to archive '$archive_name'"
	run_borg_create --exclude 'sh:**/.Trash' "$BORG_REPO::$archive_name" "$marker_file" "$target_path"
	if [ "$borg_status" -ne 0 ] && ! is_borg_warning "$borg_status"; then
		printError "Backup of '$target_name' failed (Borg exit code $borg_status)"
		return 1
	fi

	list_backed_up "$current_file" >"$state_file.new" && mv "$state_file.new" "$state_file"
	delete_batch_archives

	if [ "$borg_status" -ne 0 ]; then
		printError "Backup of '$target_name' finished with warnings (Borg exit code $borg_status)"
		return "$EXIT_WARNING"
	fi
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

	# Normalize the path (`//`, `/./`, trailing `/`), so that it matches the ones from Borg
	target_path=$(printf '%s\n' "$ICLOUD_DRIVE_ROOT/$folder_name/" |
		LC_ALL=C awk '{ gsub(/\/(\.?\/)+/, "/"); sub(/\/$/, ""); print }')
	if [ "$folder_name" = . ]; then
		folder_name="iCloud Drive"
	fi

	if [ ! -e "$target_path" ]; then
		printError "Skipping missing iCloud folder: $target_path"
		continue
	fi

	select_state "$target_path"
	backup_target "$folder_name" "$target_path" || {
		folder_status=$?
		if [ "$folder_status" -ne "$EXIT_WARNING" ]; then
			printError "'$folder_name' was not backed up completely"
		fi
		if [ "$exit_status" -ne 1 ]; then
			exit_status=$folder_status
		fi
	}
	evict_target "$target_path"
	rm -f "$current_file" "$pending_file" "$paths_file" "$batch_file" "$batch_file.all" "$batch_file.done" \
		"$evicted_file" "$evicted_file.new" "$downloads_file" "$downloads_file.new"
done

if [ "$exit_status" -eq "$EXIT_WARNING" ]; then
	printError "iCloud Drive Backup finished with warnings"
elif [ "$exit_status" -ne 0 ]; then
	printError "iCloud Drive Backup failed for at least one folder"
fi
exit "$exit_status"
}

printInfo "iCloud Drive Backup Complete"
