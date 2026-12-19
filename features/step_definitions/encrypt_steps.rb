Given("the data file tree {string} contains in the clear:") do |path, table|
  @file_tree = Bard::Backup::S3Tree.new(path: namespaced(path), **credentials)
  @file_tree.empty!
  table.hashes.each { |row| @file_tree.put_body(row["key"], row["content"]) }
end

Given("the data file tree {string} contains encrypted with key {string}:") do |path, key, table|
  @file_tree = Bard::Backup::S3Tree.new(path: namespaced(path), encryption_key: key, **credentials)
  @file_tree.empty!
  table.hashes.each { |row| @file_tree.put_body(row["key"], row["content"]) }
end

When("I encrypt the existing backups with key {string}") do |key|
  encrypt_existing!(encryption_key: key)
end

When("I encrypt the existing backups with key {string}, previously {string}") do |key, previous_key|
  encrypt_existing!(encryption_key: key, previous_encryption_key: previous_key)
end

Then("the data file {string} should read back as {string} with key {string}") do |file, content, key|
  expect(@file_tree.with(encryption_key: key).get(file)).to eq(content)
end

def encrypt_existing!(**keys)
  bucket, project_name = @file_tree.path.split("/", 2)
  Bard::Backup.encrypt_existing!(
    [{ type: :s3, path: @s3_tree.path, **keys, **credentials }],
    data_paths: ["data"],
    project_name:,
    bucket:,
    **keys,
    **credentials,
  )
end

After do
  @file_tree&.empty!
end
