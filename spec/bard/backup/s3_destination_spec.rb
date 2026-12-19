require "spec_helper"

RSpec.describe Bard::Backup::S3Destination do
  describe "#s3_tree" do
    context "when Rails credentials provide AWS keys for this destination's name" do
      let(:creds) do
        {
          path: "bucket/folder",
          access_key_id: "AKIA",
          secret_access_key: "SECRET",
          region: "us-east-1",
        }
      end

      before do
        stub_const(
          "Rails",
          double(application: double(credentials: double(bard_backup: creds.merge(name: "primary")))),
        )
      end

      it "merges Rails credentials by name so S3Tree gets path and AWS keys" do
        destination = described_class.new({ name: "primary", type: :s3 })

        expect(Bard::Backup::S3Tree).to receive(:new).with(
          endpoint: "https://s3.us-east-1.amazonaws.com",
          path: "bucket/folder",
          access_key_id: "AKIA",
          secret_access_key: "SECRET",
          region: "us-east-1",
        )

        destination.s3_tree
      end

      it "lets explicit config keys override Rails credentials" do
        destination = described_class.new({
          name: "primary",
          type: :s3,
          access_key_id: "OVERRIDE",
        })

        expect(Bard::Backup::S3Tree).to receive(:new).with(
          hash_including(access_key_id: "OVERRIDE", secret_access_key: "SECRET"),
        )

        destination.s3_tree
      end
    end

    context "when Rails credentials are absent" do
      before do
        hide_const("Rails")
      end

      it "passes through whatever the user provided" do
        destination = described_class.new({
          name: "primary",
          type: :s3,
          path: "explicit/path",
          access_key_id: "k",
          secret_access_key: "s",
          region: "us-west-2",
        })

        expect(Bard::Backup::S3Tree).to receive(:new).with(
          endpoint: "https://s3.us-west-2.amazonaws.com",
          path: "explicit/path",
          access_key_id: "k",
          secret_access_key: "s",
          region: "us-west-2",
        )

        destination.s3_tree
      end
    end
  end

  describe "encryption key resolution" do
    before { hide_const("Rails") }

    def s3_destination(extra = {})
      described_class.new({
        name: "x", type: :s3, path: "bucket/x", region: "us-west-2",
        access_key_id: "k", secret_access_key: "s", **extra,
      })
    end

    it "uses the explicit encryption key when given" do
      expect(s3_destination(encryption_key: "explicit").s3_tree.encryption_key).to eq("explicit")
    end

    it "gives S3Tree the previous key too, so backups stored under it still restore" do
      expect(s3_destination(encryption_key: "new", previous_encryption_key: "old").s3_tree.previous_encryption_key).to eq("old")
    end

    it "leaves S3Tree unencrypted when no key is given" do
      expect(s3_destination.s3_tree.encryption_key).to be_nil
    end

    it "exposes nil from #encryption_key when no key is given" do
      expect(s3_destination.encryption_key).to be_nil
    end
  end

  describe "#encryption_key" do
    it "resolves the key supplied by Rails credentials" do
      stub_const(
        "Rails",
        double(application: double(credentials: double(bard_backup: {
          name: "primary",
          path: "bucket/folder",
          access_key_id: "x",
          secret_access_key: "y",
          encryption_key: "from-credentials",
        }))),
      )

      destination = described_class.new({ name: "primary", type: :s3 })

      expect(destination.encryption_key).to eq("from-credentials")
    end
  end

  describe "#call" do
    let(:client) { Aws::S3::Client.new(stub_responses: true, region: "us-west-2", access_key_id: "k", secret_access_key: "s") }

    before do
      hide_const("Rails")
      stub_const("Backhoe", FakeBackhoe.new)
      allow(Bard::Config).to receive(:current).and_return(double(project_name: "app"))
      allow(Aws::S3::Client).to receive(:new).and_return(client)
      client.stub_responses(:get_object_lock_configuration, "ObjectLockConfigurationNotFoundError")
      client.stub_responses(:list_objects_v2, contents: [])
      client.stub_responses(:put_object, ->(context) { uploads << [context.params[:key], context.params[:body].read]; {} })
    end

    let(:uploads) { [] }

    def s3_destination(extra = {})
      described_class.new({
        name: "bard-backup", type: :s3, path: "bard-backup/app", region: "us-west-2",
        access_key_id: "k", secret_access_key: "s", now: Time.parse("2026-12-18T13:00:04Z"), **extra,
      })
    end

    it "refuses to dump or upload anything without an encryption key" do
      expect(Backhoe).not_to receive(:dump)

      expect { s3_destination.call }.to raise_error(Bard::Backup::MissingEncryptionKey,
        "Refusing to upload the database dump to bard-backup/app unencrypted: no encryption_key is set. " \
        "Add encryption_key to the bard_backup entry in the Rails credentials, or set allow_unencrypted: true to upload unencrypted on purpose.")
      expect(client.api_requests).to be_empty
    end

    it "uploads the dump unencrypted when the destination allows it" do
      s3_destination(allow_unencrypted: true).call

      expect(uploads).to eq([["app/2026-12-18T13:00:04Z.sql.gz", "DATA"]])
    end

    it "takes allow_unencrypted from the destination's Rails credentials" do
      stub_const("Rails", double(application: double(credentials: double(bard_backup: { name: "bard-backup", allow_unencrypted: true }))))

      s3_destination.call

      expect(uploads.size).to eq(1)
    end

    it "uploads the dump encrypted when it has a key" do
      s3_destination(encryption_key: "key").call

      expect(Bard::Backup::Encryptor.new("key").decrypt(uploads.first.last)).to eq("DATA")
    end
  end

  describe "#info" do
    it "exposes the resolved name/type/path/region after credential merge" do
      stub_const(
        "Rails",
        double(application: double(credentials: double(bard_backup: {
          name: "primary",
          path: "bucket/folder",
          region: "eu-west-1",
          access_key_id: "x",
          secret_access_key: "y",
        }))),
      )

      destination = described_class.new({ name: "primary", type: :s3 })

      expect(destination.info).to eq(
        name: "primary",
        type: :s3,
        path: "bucket/folder",
        region: "eu-west-1",
      )
    end
  end
end
