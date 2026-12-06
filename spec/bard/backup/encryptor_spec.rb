require "bard/backup/encryptor"
require "stringio"
require "tmpdir"

RSpec.describe Bard::Backup::Encryptor do
  let(:key) { "test-master-key-0123456789abcdef" }
  let(:encryptor) { described_class.new(key) }

  it "round-trips: encrypt then decrypt returns original" do
    plaintext = "hello world"
    expect(encryptor.decrypt(encryptor.encrypt(plaintext))).to eq(plaintext)
  end

  it "is deterministic: same plaintext + same key = same ciphertext" do
    plaintext = "deterministic test"
    expect(encryptor.encrypt(plaintext)).to eq(encryptor.encrypt(plaintext))
  end

  it "produces different ciphertext for different plaintext" do
    expect(encryptor.encrypt("aaa")).not_to eq(encryptor.encrypt("bbb"))
  end

  it "raises on wrong key" do
    ciphertext = encryptor.encrypt("secret")
    wrong = described_class.new("wrong-key-0123456789abcdefgh")
    expect { wrong.decrypt(ciphertext) }.to raise_error(OpenSSL::Cipher::CipherError)
  end

  it "round-trips binary data" do
    binary = (0..255).map(&:chr).join.b
    expect(encryptor.decrypt(encryptor.encrypt(binary))).to eq(binary)
  end

  it "round-trips empty string" do
    expect(encryptor.decrypt(encryptor.encrypt(""))).to eq("")
  end

  it "raises CipherError on input too short to hold an IV and auth tag" do
    expect { encryptor.decrypt("short") }.to raise_error(OpenSSL::Cipher::CipherError)
  end

  describe "#encrypting_reader" do
    def reader_for(data)
      path = File.join(Dir.mktmpdir, "dump")
      File.binwrite(path, data)
      encryptor.encrypting_reader(path)
    end

    [0, 1, 1024 * 1024 - 1, 1024 * 1024, 3 * 1024 * 1024 + 7].each do |bytes|
      it "reads as the same bytes #encrypt returns for a #{bytes}-byte file" do
        data = Random.new(bytes).bytes(bytes)
        reader = reader_for(data)
        expect(reader.size).to eq(encryptor.encrypt(data).bytesize)
        expect(reader.read).to eq(encryptor.encrypt(data))
      end
    end

    it "reads in pieces, into a buffer, after a rewind, and through IO.copy_stream" do
      data = Random.new(2).bytes(2 * 1024 * 1024 + 3)
      expected = encryptor.encrypt(data)
      reader = reader_for(data)

      pieces = +"".b
      buffer = +""
      pieces << buffer while reader.read(7777, buffer)
      expect(pieces).to eq(expected)
      expect(reader.read(1)).to be_nil
      expect(reader.read).to eq("")

      reader.rewind
      out = StringIO.new(+"".b)
      IO.copy_stream(reader, out)
      expect(out.string).to eq(expected)
      reader.close
    end
  end
end
