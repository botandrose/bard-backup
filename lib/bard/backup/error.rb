module Bard
  class Backup
    class Error < StandardError; end

    class MissingEncryptionKey < Error
      def initialize(upload)
        super("Refusing to upload #{upload} unencrypted: no encryption_key is set. " \
          "Add encryption_key to the bard_backup entry in the Rails credentials, or set allow_unencrypted: true to upload unencrypted on purpose.")
      end
    end
  end
end
