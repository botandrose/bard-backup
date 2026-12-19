require "time"
require "bard/backup/s3_tree"
require "bard/backup/encryptor"
require "bard/backup/deleter"
require "bard/backup/destination"

module Bard
  class Backup
    class Rekey < Struct.new(:tree_config, :to_key, :from_key, keyword_init: true)
      def self.call(...)
        new(...).tap(&:check_dumps!).call
      end

      # A data file under an unknown key looks like any other binary, but a dump gives the rotation away
      def check_dumps!
        stored_tree.files.grep(/\.sql\.gz\z/).each do |file|
          stored = read(file)
          plaintext(file, stored) if stored && !under_target_key?(stored)
        end
      end

      def call
        result = { path: tree_config[:path], encrypted: [], skipped: [], gone: [] }
        stored_tree.files.each do |file|
          stored = read(file)
          if stored.nil?
            result[:gone] << file
          elsif under_target_key?(stored)
            result[:skipped] << file
          else
            rewrite(file, stored)
            result[:encrypted] << file
          end
        end
        result
      end

      private

      def read(file)
        stored_tree.get(file).b
      rescue Aws::S3::Errors::NoSuchKey
        nil # the hourly backup pruned it after we listed it
      end

      def rewrite(file, stored)
        body = plaintext(file, stored)
        lock = { retain_until: retain_until(file) }
        target_tree.with(**lock).put_body(file, body)
        return if reads_back?(file, body)

        stored_tree.with(**lock).put_body(file, stored)
        raise Error, "#{file} did not read back intact after encrypting, so its original was put back"
      end

      def plaintext(file, stored)
        decrypted = Encryptor.new(from_key).try_decrypt(stored) if from_key
        decrypted ||= stored if plain?(file, stored)
        decrypted || raise(Error, "Refusing to encrypt #{tree_config[:path]}/#{file}: it looks encrypted already, under a key other than " \
          "encryption_key#{" and previous_encryption_key" if from_key}, and encrypting it twice would make it unrestorable. " \
          "Set previous_encryption_key in the bard_backup entry in the Rails credentials to the key it is under, and rerun.")
      end

      def plain?(file, stored)
        if !Encryptor.ciphertext_size?(stored)
          true
        elsif file.end_with?(".sql.gz")
          stored.start_with?("\x1f\x8b".b)
        else
          from_key.nil?
        end
      end

      # S3 rejects a lock date in the past, so a dump the hourly run is about to delete gets none
      def retain_until(file)
        timestamp = file[/\A(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)\.sql\.gz\z/, 1]
        if timestamp && object_lock_enabled?
          date = Deleter.retain_until(Time.parse(timestamp))
          date if date > Time.now
        end
      end

      def object_lock_enabled?
        @object_lock_enabled = stored_tree.object_lock_enabled? if @object_lock_enabled.nil?
        @object_lock_enabled
      end

      def reads_back?(file, body)
        target_tree.get(file).b == body
      rescue OpenSSL::Cipher::CipherError
        false
      end

      def under_target_key?(stored)
        !target_encryptor.try_decrypt(stored).nil?
      end

      def stored_tree
        @stored_tree ||= S3Tree.new(**tree_config)
      end

      def target_tree
        @target_tree ||= S3Tree.new(**tree_config, encryption_key: to_key)
      end

      def target_encryptor
        @target_encryptor ||= Encryptor.new(to_key)
      end
    end
  end
end
