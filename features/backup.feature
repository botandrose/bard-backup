Feature: Backing up databases to S3
  Scenario: Uploading a new dump to the bucket
    Given the S3 bucket "bard-backup-test/test" contains the backups from "features/fixtures/before_files.txt"
    When I run the backup at "2024-07-25T12:00:03Z" unencrypted
    Then the bucket should contain the backups from "features/fixtures/after_files.txt"

  Scenario: Refusing to upload a dump without an encryption key
    Given the S3 bucket "bard-backup-test/test-unencrypted" is empty for backups
    When I run the backup at "2024-07-25T12:00:03Z" without an encryption key
    Then the backup should be refused for having no encryption key
    And the bucket should be empty

  Scenario: Uploading an encrypted dump to the bucket
    Given the S3 bucket "bard-backup-test/test-encrypted" is empty for backups
    When I run the backup at "2024-07-25T12:00:03Z" with encryption key "test-master-key-0123456789abcdef"
    Then the raw S3 content of the latest backup should not equal the unencrypted dump
    And decrypting the latest backup with key "test-master-key-0123456789abcdef" should return the unencrypted dump
