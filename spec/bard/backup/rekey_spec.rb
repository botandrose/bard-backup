require "spec_helper"

RSpec.describe Bard::Backup::Rekey do
  let(:key) { "test-master-key-0123456789abcdef" }
  let(:old_key) { "old-master-key-0123456789abcdef" }
  let(:tree_config) { { path: "bucket/project", access_key_id: "abc", secret_access_key: "123", region: "us-west-2" } }
  let(:bucket) { {} }
  let(:puts_seen) { [] }
  let(:listed_but_gone) { [] }
  let(:locks) { {} }
  let(:client) { Aws::S3::Client.new(stub_responses: true) }

  before do
    client.stub_responses(:get_object_lock_configuration, "ObjectLockConfigurationNotFoundError")
    client.stub_responses(:put_object, ->(context) {
      puts_seen << context.params[:key]
      locks[context.params[:key]] = context.params.values_at(:object_lock_mode, :object_lock_retain_until_date)
      bucket[context.params[:key]] = context.params[:body].b
      {}
    })
    client.stub_responses(:get_object, ->(context) { bucket.key?(context.params[:key]) ? { body: bucket[context.params[:key]] } : "NoSuchKey" })
    client.stub_responses(:list_objects_v2, ->(context) {
      { contents: (bucket.keys + listed_but_gone).map { |key| { key:, etag: %("etag") } }, is_truncated: false }
    })
    allow(Aws::S3::Client).to receive(:new).and_return(client)
  end

  def stored(name) = bucket.fetch("project/#{name}")
  def store(name, body) = bucket["project/#{name}"] = body.b
  def decrypt(name, with: key) = Bard::Backup::Encryptor.new(with).decrypt(stored(name))

  it "encrypts plaintext objects in place and reports them" do
    store("2024-07-25T12:00:00Z.sql.gz", "\x1f\x8bdump \xff".b)
    store("data/cat.jpg", "catdata")

    result = described_class.call(tree_config:, to_key: key)

    expect(result).to eq(path: "bucket/project", encrypted: ["2024-07-25T12:00:00Z.sql.gz", "data/cat.jpg"], skipped: [], gone: [])
    expect(decrypt("2024-07-25T12:00:00Z.sql.gz")).to eq("\x1f\x8bdump \xff".b)
    expect(decrypt("data/cat.jpg")).to eq("catdata")
  end

  it "skips an object that disappears mid-run, as when the hourly backup prunes an old dump" do
    store("a.sql.gz", "\x1f\x8bdump".b)
    listed_but_gone << "project/2024-07-25T11:00:00Z.sql.gz"

    result = described_class.call(tree_config:, to_key: key)

    expect(result).to eq(path: "bucket/project", encrypted: ["a.sql.gz"], skipped: [], gone: ["2024-07-25T11:00:00Z.sql.gz"])
    expect(bucket.keys).to eq(["project/a.sql.gz"])
  end

  it "leaves objects already encrypted under the key alone, so a rerun is a no-op" do
    store("a.sql.gz", Bard::Backup::Encryptor.new(key).encrypt("dump"))

    result = described_class.call(tree_config:, to_key: key)

    expect(result).to eq(path: "bucket/project", encrypted: [], skipped: ["a.sql.gz"], gone: [])
    expect(puts_seen).to be_empty
  end

  it "treats objects too short to be ciphertext as plaintext" do
    store("tiny.txt", "hi")

    described_class.call(tree_config:, to_key: key)

    expect(decrypt("tiny.txt")).to eq("hi")
  end

  it "re-keys objects encrypted under a previous key" do
    store("a.sql.gz", Bard::Backup::Encryptor.new(old_key).encrypt("dump"))

    described_class.call(tree_config:, to_key: key, from_key: old_key)

    expect(decrypt("a.sql.gz")).to eq("dump")
  end

  it "encrypts a plain dump too when re-keying from a previous key" do
    store("a.sql.gz", "\x1f\x8bdump".b)

    described_class.call(tree_config:, to_key: key, from_key: old_key)

    expect(decrypt("a.sql.gz")).to eq("\x1f\x8bdump".b)
  end

  ["a.sql.gz", "data/cat.jpg"].each do |file|
    it "refuses #{file} under neither key rather than encrypting it twice" do
      store(file, Bard::Backup::Encryptor.new("some-other-key-0123456789abcd").encrypt("content"))

      expect { described_class.call(tree_config:, to_key: key, from_key: old_key) }
        .to raise_error(Bard::Backup::Error, /bucket\/project\/#{Regexp.escape(file)}.*previous_encryption_key/)
      expect(puts_seen).to be_empty
    end
  end

  it "refuses a dump under another key when no previous key is given, before rewriting any other dump" do
    store("a.sql.gz", "\x1f\x8bdump".b)
    store("b.sql.gz", Bard::Backup::Encryptor.new(old_key).encrypt("\x1f\x8bdump".b))

    expect { described_class.call(tree_config:, to_key: key) }
      .to raise_error(Bard::Backup::Error, /bucket\/project\/b\.sql\.gz.*previous_encryption_key/)
    expect(puts_seen).to be_empty
  end

  context "when the bucket has Object Lock enabled" do
    let(:encrypted) { Bard::Backup::Encryptor.new(old_key).encrypt("\x1f\x8bdump".b) }

    before do
      allow(Time).to receive(:now).and_return(Time.utc(2027, 1, 10))
      client.stub_responses(:get_object_lock_configuration, object_lock_configuration: { object_lock_enabled: "Enabled" })
    end

    it "locks a rewritten dump until the retention policy would delete it" do
      store("2027-01-01T00:00:04Z.sql.gz", encrypted)

      described_class.call(tree_config:, to_key: key, from_key: old_key)

      expect(locks).to eq("project/2027-01-01T00:00:04Z.sql.gz" => ["GOVERNANCE", Time.utc(2052, 1, 1)])
    end

    it "leaves a dump whose lock would already have ended to the bucket's default, since S3 rejects a past date" do
      store("2027-01-07T13:00:04Z.sql.gz", encrypted)

      described_class.call(tree_config:, to_key: key, from_key: old_key)

      expect(locks).to eq("project/2027-01-07T13:00:04Z.sql.gz" => [nil, nil])
    end

    it "does not lock a file that is not named for a backup" do
      store("data/cat.jpg", "catdata")

      described_class.call(tree_config:, to_key: key)

      expect(locks).to eq("project/data/cat.jpg" => [nil, nil])
    end
  end

  it "puts the original back and stops when the rewritten object does not read back intact" do
    store("a.sql.gz", "\x1f\x8bdump".b)
    store("b.sql.gz", "\x1f\x8bother".b)
    allow_any_instance_of(Bard::Backup::Encryptor).to receive(:encrypt).and_wrap_original do |original, body|
      original.call(body)[0..-2]
    end

    expect { described_class.call(tree_config:, to_key: key) }
      .to raise_error(Bard::Backup::Error, /a\.sql\.gz/)
    expect(stored("a.sql.gz")).to eq("\x1f\x8bdump".b)
    expect(stored("b.sql.gz")).to eq("\x1f\x8bother".b)
  end
end

RSpec.describe "Bard::Backup.encrypt_existing!" do
  let(:connection) { { access_key_id: "k", secret_access_key: "s", region: "us-west-2" } }
  let(:bucket) { {} }

  before do
    client = Aws::S3::Client.new(stub_responses: true)
    client.stub_responses(:get_object_lock_configuration, "ObjectLockConfigurationNotFoundError")
    client.stub_responses(:put_object, ->(context) { bucket[context.params[:key]] = context.params[:body].b; {} })
    client.stub_responses(:get_object, ->(context) { { body: bucket.fetch(context.params[:key]) } })
    client.stub_responses(:list_objects_v2, ->(context) {
      { contents: bucket.keys.grep(/\A#{context.params[:prefix]}/).map { |key| { key:, etag: %("etag") } }, is_truncated: false }
    })
    allow(Aws::S3::Client).to receive(:new).and_return(client)
  end

  def under(key, body) = Bard::Backup::Encryptor.new(key).encrypt(body.b)

  def encrypt_existing!(**keys)
    Bard::Backup.encrypt_existing!([{ name: "primary", type: :s3, path: "bard-backup/dumps", **connection, **keys }],
      data_paths: ["data"], project_name: "files", **connection, **keys)
  end

  it "moves the dumps and the data files from the previous key to the new one" do
    bucket.merge!("dumps/a.sql.gz" => under("old", "\x1f\x8bdump"), "files/data/cat.jpg" => under("old", "catdata"))

    encrypt_existing!(encryption_key: "new", previous_encryption_key: "old")

    expect(bucket).to eq("dumps/a.sql.gz" => under("new", "\x1f\x8bdump"), "files/data/cat.jpg" => under("new", "catdata"))
  end

  it "changes nothing when a dump shows the key was rotated without naming the previous one" do
    bucket.merge!("dumps/a.sql.gz" => under("old", "\x1f\x8bdump"), "files/data/cat.jpg" => under("old", "catdata"))

    expect { encrypt_existing!(encryption_key: "new") }.to raise_error(Bard::Backup::Error, /previous_encryption_key/)
    expect(bucket).to eq("dumps/a.sql.gz" => under("old", "\x1f\x8bdump"), "files/data/cat.jpg" => under("old", "catdata"))
  end

  it "refuses a destination that has no encryption key" do
    expect {
      Bard::Backup.encrypt_existing!([{ name: "primary", type: :s3, path: "bucket/project", region: "us-west-2" }], data_paths: [])
    }.to raise_error(Bard::Backup::Error, /encryption_key for primary/)
  end

  it "refuses a data file tree that has no encryption key" do
    expect {
      Bard::Backup.encrypt_existing!([], data_paths: ["data"], project_name: "project", region: "us-west-2")
    }.to raise_error(Bard::Backup::Error, /encryption_key for bard-data\/project/)
  end
end
