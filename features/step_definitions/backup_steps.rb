require "bard/backup/encryptor"

Given("the S3 bucket {string} contains the backups from {string}") do |path, fixture_path|
  @s3_tree = Bard::Backup::S3Tree.new(path: namespaced(path), **credentials)
  @s3_tree.empty!
  fixture_lines(fixture_path).each do |file_path|
    @s3_tree.put_body file_path, "TEST"
  end
end

Given("the S3 bucket {string} is empty for backups") do |path|
  @s3_tree = Bard::Backup::S3Tree.new(path: namespaced(path), **credentials)
  @s3_tree.empty!
end

When("I run the backup at {string} unencrypted") do |timestamp|
  @fake_backhoe = FakeBackhoe.new
  stub_const("Backhoe", @fake_backhoe)
  Bard::Backup::Database.create!(type: :s3, path: @s3_tree.path, now: Time.parse(timestamp), allow_unencrypted: true, **credentials)
end

When("I run the backup at {string} without an encryption key") do |timestamp|
  stub_const("Backhoe", FakeBackhoe.new)
  Bard::Backup::Database.create!(type: :s3, path: @s3_tree.path, now: Time.parse(timestamp), **credentials)
rescue Bard::Backup::Error => @error
end

When("I run the backup at {string} with encryption key {string}") do |timestamp, key|
  @fake_backhoe = FakeBackhoe.new
  stub_const("Backhoe", @fake_backhoe)
  @encryption_key = key
  Bard::Backup::Database.create!(type: :s3, path: @s3_tree.path, now: Time.parse(timestamp), encryption_key: key, **credentials)
end

Then("the bucket should contain the backups from {string}") do |fixture_path|
  expect(@s3_tree.list_objects.keys).to eq(fixture_lines(fixture_path))
end

Then("the backup should be refused for having no encryption key") do
  expect(@error).to be_a(Bard::Backup::MissingEncryptionKey)
  expect(@error.message).to start_with("Refusing to upload the database dump to #{@s3_tree.path} unencrypted")
end

Then("the bucket should be empty") do
  expect(@s3_tree.list_objects).to be_empty
end

Then("the raw S3 content of the latest backup should not equal the unencrypted dump") do
  file_name = @s3_tree.list_objects.keys.last
  raw_s3_tree = Bard::Backup::S3Tree.new(path: @s3_tree.path, **credentials)
  response = raw_s3_tree.send(:client).get_object(bucket: raw_s3_tree.bucket_name, key: [raw_s3_tree.folder_prefix, file_name].compact.join("/"))
  @raw_content = response.body.read
  expect(@raw_content).not_to eq("DATA")
end

Then("decrypting the latest backup with key {string} should return the unencrypted dump") do |key|
  encryptor = Bard::Backup::Encryptor.new(key)
  decrypted = encryptor.decrypt(@raw_content)
  expect(decrypted).to eq("DATA")
end

After do
  if @s3_tree
    @s3_tree.empty!
  end
end

def fixture_lines(path)
  File.read(path).split("\n").map(&:strip)
end

def credentials
  @credentials ||= JSON.load_file("spec/support/credentials.json").transform_keys(&:to_sym)
end
