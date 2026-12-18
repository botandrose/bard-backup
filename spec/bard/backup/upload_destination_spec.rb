require "spec_helper"

RSpec.describe Bard::Backup::UploadDestination do
  describe "encryption key resolution" do
    before { hide_const("Rails") }

    it "uses the explicit key when given" do
      destination = described_class.new({ type: :upload, urls: ["https://example.com"], encryption_key: "explicit" })

      expect(destination.send(:encryption_key)).to eq("explicit")
    end

    it "is nil when no key is given" do
      destination = described_class.new({ type: :upload, urls: ["https://example.com"] })

      expect(destination.send(:encryption_key)).to be_nil
    end
  end

  describe "#call" do
    before do
      hide_const("Rails")
      stub_const("Backhoe", FakeBackhoe.new)
    end

    def upload_destination(extra = {})
      described_class.new({ type: :upload, urls: ["https://example.com/presigned"], **extra }).tap do |destination|
        allow(destination).to receive(:upload_to_url)
      end
    end

    it "refuses to dump or upload anything without an encryption key" do
      destination = upload_destination
      expect(Backhoe).not_to receive(:dump)

      expect { destination.call }.to raise_error(Bard::Backup::MissingEncryptionKey,
        /\ARefusing to upload the database dump to its upload URLs unencrypted: no encryption_key is set\./)
      expect(destination).not_to have_received(:upload_to_url)
    end

    it "uploads when the destination allows it unencrypted" do
      destination = upload_destination(allow_unencrypted: true)

      destination.call

      expect(destination).to have_received(:upload_to_url).with("https://example.com/presigned", anything)
    end

    it "uploads when it has a key" do
      destination = upload_destination(encryption_key: "key")

      destination.call

      expect(destination).to have_received(:upload_to_url).with("https://example.com/presigned", anything)
    end
  end
end
