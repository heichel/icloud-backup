# iCloud Backup Script

Small POSIX shell script to back up selected iCloud Drive folders with Borg on macOS.

## How it works

For each folder listed in `ICLOUD_BACKUP_DIRS`, the backup script is designed to:

1. Force-download (materialize) files that are new or changed since the last backup
2. Run `borg create` to create a new archive in the configured backup repository. The archive always contains all files, but Borg reuses the data of unchanged files without reading them
3. Evict local copies to free disk space

### Incremental downloads

After each backup, the script remembers the modification time and size of all backed-up files. In the next run, only files where one of these differs are downloaded. Borg is run with `--files-cache=mtime,size` so that it makes the same decision.

- The first run downloads everything, folder by folder. This also happens after Borg's local cache was deleted, when using a different repository, or on a different Mac.
- Only downloading changed files requires macOS 14 or newer. Older versions replace evicted files with `.icloud` placeholders, so everything has to be downloaded every time.
- A file that was changed without changing its modification time or size is not noticed.
- The file lists are stored in `icloud-backup` inside Borg's cache directory for the repository. Each archive also contains an empty `files-cache-marker` file from there, which keeps Borg from forgetting unchanged files.

## Improving the Performance (optional)

Downloading and evicting is done using `brctl` (bird CLI) by default which comes with macOS.

However, `brctl download` just requests the download asynchronously, so files might not be downloaded when Borg accesses them. The backup will still work but Borg seeing files as "changed during backup" while iCloud downloads them lazily. This disturbs the incremental backup functionality leading to Borg potentially backing up every file again the next time and using significantly more storage (see [borg/discussions/8676](https://github.com/borgbackup/borg/discussions/8676)).

To solve this, a custom cloud file manager like [Cloud File CLI (heichel/cloudfile)](https://github.com/heichel/cloudfile) can be used that offers a synchronous option. Just follow the installation instructions and set the `DOWNLOAD_COMMAND` env variable.

## Prerequisites

- macOS (includes `brctl`)
- [BorgBackup](https://www.borgbackup.org/)
- Set up a Borg repository (see [docs](https://borgbackup.readthedocs.io/en/1.4-maint/usage/init.html)). A great option for affordable backup storage compatible with Borg is a Storage Box from [Hetzner](https://hetzner.cloud/?ref=ikQf2yXpAaDp)*
- [1Password CLI (`op`)](https://developer.1password.com/docs/cli/)
- Add item with the Borg repository password to your 1Password vault
- Standard tools included in macOS: `find`, `stat`, `awk`, `sh`, …
- Optional: [Cloud File CLI (heichel/cloudfile)](https://github.com/heichel/cloudfile)

## Configuration

1. Copy `.env.example` to `.env`.
2. Fill in all required values.

Required variables:

- `BORG_REPO`: Borg repository URL/path
- `OP_REFERENCE_PASSWORD`: 1Password secret reference to the Borg passphrase
- `ICLOUD_BACKUP_DIRS`: newline-delimited list of folder paths inside iCloud Drive

**Note**: While you could just set `ICLOUD_BACKUP_DIRS='.'` to backup the whole iCloud Drive at once, the first run would download every file at once and thus require you to have enough storage available on your Mac. Instead, provide individual folder names / paths so that the backup is done in chunks. The script will only download the current chunk and free up the space after backing it up. Choose the size of these chunks depending on your available disk space.

Optional variables:

- `ICLOUD_DRIVE_ROOT`: defaults to
  `$HOME/Library/Mobile Documents/com~apple~CloudDocs`
- `DOWNLOAD_COMMAND`: command used before backup for each new or changed file;
  defaults to `brctl download` (recommendation: use `cloudfile materialize-sync`)
- `EVICT_COMMAND`: command used after backup for each file;
  defaults to `brctl evict` (recommendation: use `cloudfile evict`)

Example:

```env
BORG_REPO='ssh://backup/~/iCloud-Test'
OP_REFERENCE_PASSWORD='op://Personal/Borg/credential'
ICLOUD_BACKUP_DIRS='personal
work
Personal/Tax Documents'
ICLOUD_DRIVE_ROOT="$HOME/Library/Mobile Documents/com~apple~CloudDocs"
DOWNLOAD_COMMAND="cloudfile materialize-sync"
EVICT_COMMAND="cloudfile evict"
```

## Usage

Run from the repository root:

```sh
sh backup.sh
```

The script loads `.env`, reads `BORG_PASSPHRASE` via `op read`, then processes each configured folder.

## Notes

- `ICLOUD_BACKUP_DIRS` is newline-delimited so paths can include spaces.
- Missing folders are skipped with an error message.
- Each folder gets its own archive, named with the local timestamp and the folder: `YYYY-MM-DDTHH-MM-SS-<folder>` (`/`, spaces, `:`, `{` and `}` in the folder become `_`).
- The Borg repository is checked before anything is downloaded. If the passphrase can't be read or the repository can't be accessed, the script stops right away.
- Borg warnings (e.g. a file changed during backup or couldn't be read) and folders that fail to back up don't stop the run.
- Exit status: `0` = success, `3` = finished with Borg warnings, `130` = interrupted with Ctrl-C, anything else = error (at least one folder wasn't backed up).
