require "json"
require "digest/md5"
require "bard/backup/s3_tree"
require "bard/backup/error"

module Bard
  class Backup
    class FileTree
      MANIFEST_PATH = ".bard-file-tree-sync.json"
      DEFAULT_BUCKET = "bard-data"

      def self.create!(data_paths: nil, allow_unencrypted: false, **options)
        data_paths ||= configured_data_paths
        tree_config = s3_tree_config(data_paths:, **options)
        if tree_config
          raise MissingEncryptionKey, "the data files to #{tree_config[:path]}" unless tree_config[:encryption_key] || allow_unencrypted
          new(S3Tree.new(**tree_config), data_paths).call
        end
      end

      def self.s3_tree_config(data_paths: nil, project_name: nil, bucket: DEFAULT_BUCKET, **s3_config)
        data_paths ||= configured_data_paths
        return if data_paths.empty?
        project_name ||= Bard::Config.current.project_name if defined?(Bard::Config)
        { path: "#{bucket}/#{project_name}", **s3_config }
      end

      def self.configured_data_paths
        defined?(Bard::Config) ? Bard::Config.current.data : []
      end

      def initialize(s3_tree, data_paths)
        @s3_tree = s3_tree
        @data_paths = data_paths
      end

      def call
        File.open("#{MANIFEST_PATH}.lock", File::CREAT | File::RDWR) do |lock|
          return unless lock.flock(File::LOCK_EX | File::LOCK_NB)

          manifest = load_manifest
          local_files = collect_local_files

          if manifest.empty?
            sync_from_s3(local_files)
          else
            sync_from_manifest(local_files, manifest)
          end
        end
      end

      private

      attr_reader :s3_tree, :data_paths

      def sync_from_manifest(local_files, manifest)
        new_manifest = {}

        local_files.each do |path, stat|
          cached = manifest[path]
          if cached && cached["mtime"] == stat[:mtime] && cached["size"] == stat[:size]
            new_manifest[path] = cached
          else
            md5 = Digest::MD5.file(path).hexdigest
            if cached && cached["md5"] == md5
              new_manifest[path] = cached.merge("mtime" => stat[:mtime])
            else
              s3_tree.put_file(path, path)
              new_manifest[path] = { "md5" => md5, "mtime" => stat[:mtime], "size" => stat[:size] }
            end
          end
        end

        removed = manifest.keys - local_files.keys
        s3_tree.delete_keys(removed)

        save_manifest(new_manifest)
      end

      def sync_from_s3(local_files)
        remote = s3_tree.list_objects
        new_manifest = {}

        local_files.each do |path, stat|
          md5 = Digest::MD5.file(path).hexdigest
          unless remote[path] == s3_tree.etag_for(path)
            s3_tree.put_file(path, path)
          end
          new_manifest[path] = { "md5" => md5, "mtime" => stat[:mtime], "size" => stat[:size] }
        end

        removed = remote.keys - local_files.keys
        s3_tree.delete_keys(removed)

        save_manifest(new_manifest)
      end

      def collect_local_files
        result = {}
        data_paths.each do |data_path|
          Dir.glob("#{data_path}/**/*").each do |file|
            next unless File.file?(file)
            # Rails keeps SQLite databases in storage/: the dump backs up the app's, the rest are runtime state
            next if File.basename(file).match?(/\.sqlite3(-wal|-shm|-journal)?\z/)
            stat = File.stat(file)
            result[file] = { mtime: stat.mtime.to_f, size: stat.size }
          end
        end
        result
      end

      def load_manifest
        return {} unless File.exist?(MANIFEST_PATH)
        JSON.parse(File.read(MANIFEST_PATH))
      end

      def save_manifest(manifest)
        File.write(MANIFEST_PATH, JSON.pretty_generate(manifest))
      end
    end
  end
end
