require "openssl"

module Bard
  class Backup
    class Encryptor
      CHUNK_SIZE = 1024 * 1024
      private_constant :CHUNK_SIZE

      def self.ciphertext_size?(data) = data.bytesize >= 28

      def initialize(key)
        @encrypt_key = derive_key(key, "encryption")
        @iv_key = derive_key(key, "iv-derivation")
      end

      def encrypt(data)
        data = data.b if data.encoding != Encoding::BINARY
        iv = OpenSSL::HMAC.digest("SHA256", @iv_key, data)[0, 12]
        cipher = cipher_for(iv)
        ciphertext = cipher.update(data) + cipher.final
        iv + cipher.auth_tag + ciphertext
      end

      # The IV and auth tag lead the output but depend on the whole file, so it's read in passes instead of held in memory
      def encrypting_reader(path)
        hmac = OpenSSL::HMAC.new(@iv_key, "SHA256")
        each_chunk(path) { |chunk| hmac << chunk }
        iv = hmac.digest[0, 12]
        cipher = cipher_for(iv)
        each_chunk(path) { |chunk| cipher.update(chunk) }
        cipher.final
        Reader.new(path, iv + cipher.auth_tag) { cipher_for(iv) }
      end

      class Reader
        attr_reader :size

        def initialize(path, header, &new_cipher)
          @path = path
          @header = header
          @new_cipher = new_cipher
          @size = header.bytesize + File.size(path)
          rewind
        end

        def read(length = nil, outbuf = nil)
          fill(length)
          data = @buffer.byteslice(0, length || @buffer.bytesize)
          @buffer = @buffer.byteslice(data.bytesize..)
          outbuf&.replace(data)
          return nil if data.empty? && length&.positive?
          outbuf || data
        end

        def rewind
          close
          @file = File.open(@path, "rb")
          @cipher = @new_cipher.call
          @buffer = @header.dup
          0
        end

        def close
          @file&.close
          @file = nil
        end

        private

        def fill(length)
          until @file.nil? || (length && @buffer.bytesize >= length)
            chunk = @file.read(CHUNK_SIZE)
            if chunk
              @buffer << @cipher.update(chunk)
            else
              @buffer << @cipher.final
              close
            end
          end
        end
      end

      def decrypt(data)
        data = data.b if data.encoding != Encoding::BINARY
        raise OpenSSL::Cipher::CipherError, "too short to be ciphertext" unless self.class.ciphertext_size?(data)
        cipher = OpenSSL::Cipher.new("aes-256-gcm")
        cipher.decrypt
        cipher.key = @encrypt_key
        cipher.iv = data[0, 12]
        cipher.auth_tag = data[12, 16]
        cipher.update(data[28..]) + cipher.final
      end

      def try_decrypt(data)
        decrypt(data)
      rescue OpenSSL::Cipher::CipherError
        nil
      end

      private

      def cipher_for(iv)
        cipher = OpenSSL::Cipher.new("aes-256-gcm")
        cipher.encrypt
        cipher.key = @encrypt_key
        cipher.iv = iv
        cipher
      end

      def each_chunk(path)
        File.open(path, "rb") do |file|
          while (chunk = file.read(CHUNK_SIZE))
            yield chunk
          end
        end
      end

      def derive_key(raw_key, info)
        OpenSSL::KDF.hkdf(raw_key, salt: "bard-backup-v1", info: info, length: 32, hash: "SHA256")
      end
    end
  end
end
