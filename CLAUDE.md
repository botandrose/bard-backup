# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

bard-backup is a Ruby gem that provides automated backup for Bard projects. It:
- Dumps the database, uploads to S3, deletes old backups using a retention heuristic (48 hours, 30 days, 26 weeks, 24 months, then yearly), and verifies the previous hour's backup exists.
- Syncs configured data directories to S3 via a manifest-cached file tree (`Bard::Backup::FileTree`).
- Checks on a schedule that the latest dump restores into a scratch database (`Bard::Backup::RestoreCheck`).
- Encrypts uploaded payloads at rest with AES-256-GCM (`Bard::Backup::Encryptor`), and refuses to upload without an `encryption_key` (`Bard::Backup::MissingEncryptionKey`) unless the destination sets `allow_unencrypted: true`.

## Commands

```bash
# Run the default test suite (Cucumber acceptance tests)
bundle exec rake

# Run RSpec unit tests
bundle exec rspec

# Run a single spec file
bundle exec rspec spec/bard/backup/deleter_spec.rb

# Run Cucumber acceptance tests
bundle exec cucumber

# Run a specific Cucumber feature
bundle exec cucumber features/backup.feature
```

## Test Credentials

Tests require AWS credentials at `spec/support/credentials.json`. In CI, this is generated from GitHub secrets. For local development, create it manually:

```json
{
  "access_key_id": "...",
  "secret_access_key": "...",
  "region": "..."
}
```

## Architecture

**Entry points**:
- `Bard::Backup.create!` accepts destination configs (or reads from `Bard::Config`) and delegates to destination strategies. Returns a `Bard::Backup` instance with timestamp/size/destinations.
- `Bard::Backup::FileTree.create!` syncs configured data directories to S3.
- `Bard::Backup.restore!(at:)` downloads the backup nearest `at` (or the latest when omitted), decrypts it if necessary, and loads it into the local database via `backhoe` (drop-and-create). `Bard::Backup.available` lists the available backups (as `Bard::Backup` objects carrying timestamp and size).

**Destination strategy pattern**: `Destination.build(config)` is a factory that picks the right class based on `:type`. `Destination.resolve(hashes)` is the single entry point both `Database.create!` and `Finder` use — it falls back to the configured destinations, normalizes a lone Hash/Array, and builds them. A destination's `encryption_key` comes from its config, which `tasks.rake` merges from the `bard_backup` Rails credentials entry; there is no other source.
- `S3Destination` — dumps DB locally via backhoe, uploads to S3, runs `Deleter` for retention, verifies previous hour's backup
- `UploadDestination` — dumps DB and uploads to presigned URLs (multi-threaded)

**Config DSL** (loaded via `bard/plugins/backup`; `backup` extends `Bard::Config`):
```ruby
backup do
  s3 "primary", path: "bucket/subfolder", region: "us-west-2"
end
```
Encryption at rest is required: `S3Destination`, `UploadDestination`, and `FileTree.create!`
raise `MissingEncryptionKey` before dumping or uploading when they have no `encryption_key`.
`allow_unencrypted: true` (in the credentials entry, the DSL, or `FileTree.create!`) opts out.

**Key classes**:
- `S3Tree` — `Data.define`-based S3 wrapper used by both `S3Destination` and `FileTree`. Methods: `list_objects`, `put_file`, `put_body`, `get`, `delete_keys`, `mv`, `empty!`, `object_lock_enabled?`. Supports encryption via `Encryptor`, reading what a `previous_encryption_key` wrote, STS `session_token`, and a `retain_until` that uploads under a `GOVERNANCE` Object Lock.
- `FileTree` — syncs local data paths to S3 using a local `.bard-file-tree-sync.json` manifest (mtime+size fast path, MD5 verification, falls back to remote listing on first run)
- `Encryptor` — AES-256-GCM with HKDF-derived keys and a deterministic IV (HMAC of plaintext), enabling content-addressable encryption
- `Deleter` — implements the retention policy via `Filter` structs that check time-based granularities. `Deleter.retain_until(timestamp)` gives the moment it first deletes a dump, which `S3Destination` uses as the Object Lock date when the bucket has Object Lock enabled
- `LocalBackhoe` / `CachedLocalBackhoe` — database dump strategies (cached variant avoids conflicts when running parallel destinations)
- `Finder` — lists backups across destinations and selects one: by timestamp (nearest match), the latest, or the most-recent as a `Bard::Backup` (with size + destination info). `#available` returns one `Bard::Backup` per timestamp (with size) for listing. Backs `Bard::Backup.available`/`.latest` and `Restore`
- `Restore` — downloads the backup selected by `Finder`, decrypts it via `S3Tree#get`, and loads it into the local database via backhoe (drop-and-create). Backs `Bard::Backup.restore!`
- `RestoreCheck` — restores the latest backup into a scratch database beside the live one (via `Backhoe::Load`), rejects corrupt or truncated dumps first, checks the restored tables hold data, drops the scratch database, and raises `RestoreCheck::Failed` listing every problem. Backs `Bard::Backup.check_restore!` and `bard:backup:check`
- `UploadCoverage` — raises `UncoveredUploads` when Active Storage's service keeps files on local disk outside the declared `data` paths; `bard:backup` and `bard:backup:data` run it after backing up
- `Rekey` — rewrites every object under an S3 path so it is encrypted under a key (from plaintext, or from an old key via `from_key:`, which `encrypt_existing!` takes from `previous_encryption_key`), skipping objects already under it, reading each rewrite back, and restoring each dump's Object Lock date. `check_dumps!` runs over every tree first and raises if a dump is under an unknown key, since encrypting it again would bury it. Backs `Bard::Backup.encrypt_existing!` and `bard:backup:encrypt`
- `BackupConfig` — the `backup do ... end` DSL surface (`bard`, `disabled`, `s3 name, **kwargs`); `create!` reads `bard_config.backup.destinations` from it
- `Railtie` — loads `tasks.rake` which provides `bard:backup` (DB + data), `bard:backup:data` (data only), `bard:backup:encrypt` (encrypt pre-key backups and data files), `bard:backup:check` (scheduled restore check), and `bard:backup:restore[at]` (restore/list) rake tasks in Rails apps
- `bard/plugins/backup_restore.rb` — registers the `bard backup restore [TIMESTAMP]` CLI subcommand (loaded by the `bard` CLI via `Gem.find_files`); shells out to the `bard:backup:restore` rake task
