require "aws-sdk-s3"
require "fileutils"
require "digest/md5"
require "bard/backup/encryptor"

module Bard
  class Backup
    class S3Tree < Data.define(:endpoint, :path, :access_key_id, :secret_access_key, :region, :session_token, :encryption_key, :previous_encryption_key, :retain_until)
      def initialize(**kwargs)
        kwargs[:endpoint] ||= "https://s3.#{kwargs[:region]}.amazonaws.com"
        kwargs[:session_token] ||= nil
        kwargs[:encryption_key] ||= nil
        kwargs[:previous_encryption_key] ||= nil
        kwargs[:retain_until] ||= nil
        super
      end

      def list_objects
        result = {}
        continuation_token = nil

        loop do
          response = client.list_objects_v2({
            bucket: bucket_name,
            prefix: folder_prefix ? "#{folder_prefix}/" : nil,
            continuation_token: continuation_token,
          }.compact)

          response.contents.each do |object|
            key = folder_prefix ? object.key.sub("#{folder_prefix}/", "") : object.key
            result[key] = object.etag.tr('"', "")
          end

          break unless response.is_truncated
          continuation_token = response.next_continuation_token
        end

        result
      end

      def files
        list_objects.keys
      end

      def presigned_url(filename)
        presigner = Aws::S3::Presigner.new(client: client)
        presigner.presigned_url(
          :put_object,
          bucket: bucket_name,
          key: [folder_prefix, filename].compact.join("/"),
        )
      end

      def put_file(local_path, remote_key)
        body = encryptor ? encryptor.encrypting_reader(local_path) : File.open(local_path, "rb")
        upload(remote_key, body)
      ensure
        body&.close
      end

      # S3's ETag for a single-part upload is the MD5 of the stored bytes, i.e. the ciphertext when encrypting
      def etag_for(local_path)
        return Digest::MD5.file(local_path).hexdigest unless encryptor
        reader = encryptor.encrypting_reader(local_path)
        md5 = Digest::MD5.new
        while (chunk = reader.read(1024 * 1024))
          md5 << chunk
        end
        md5.hexdigest
      end

      def put_body(remote_key, body)
        body = encryptor.encrypt(body) if encryptor
        upload(remote_key, body)
      end

      def object_lock_enabled?
        client.get_object_lock_configuration(bucket: bucket_name).object_lock_configuration.object_lock_enabled == "Enabled"
      rescue Aws::S3::Errors::ObjectLockConfigurationNotFoundError
        false
      end

      def mv(local_path)
        put_file(local_path, File.basename(local_path))
        FileUtils.rm(local_path)
      end

      def get(remote_key)
        response = client.get_object({
          bucket: bucket_name,
          key: [folder_prefix, remote_key].compact.join("/"),
        })
        body = response.body.read
        body = decrypt(body) if encryptor
        body
      end

      def delete_keys(keys)
        return if keys.empty?
        keys.each_slice(1000) do |batch|
          objects_to_delete = batch.map do |key|
            { key: [folder_prefix, key].compact.join("/") }
          end
          client.delete_objects({
            bucket: bucket_name,
            delete: {
              objects: objects_to_delete,
              quiet: true,
            },
          })
        end
      end

      def empty!
        list_objects.keys.each_slice(1000) do |batch|
          delete_keys(batch)
        end
      end

      def bucket_name
        path.split("/").first
      end

      def folder_prefix
        return nil if !path.include?("/")
        path.split("/")[1..].join("/")
      end

      private

      def upload(remote_key, body)
        params = { bucket: bucket_name, key: [folder_prefix, remote_key].compact.join("/"), body: body }
        params.merge!(object_lock_mode: "GOVERNANCE", object_lock_retain_until_date: retain_until) if retain_until
        client.put_object(params)
      end

      def encryptor
        Encryptor.new(encryption_key) if encryption_key
      end

      def decrypt(body)
        encryptor.decrypt(body)
      rescue OpenSSL::Cipher::CipherError
        older = Encryptor.new(previous_encryption_key).try_decrypt(body) if previous_encryption_key
        older ||= body.b if body.b.start_with?("\x1f\x8b".b) # a database dump stored before encryption was enabled
        older || raise
      end

      def client
        Aws::S3::Client.new({
          endpoint: endpoint,
          region: region,
          access_key_id: access_key_id,
          secret_access_key: secret_access_key,
          session_token: session_token,
        }.compact)
      end
    end
  end
end
