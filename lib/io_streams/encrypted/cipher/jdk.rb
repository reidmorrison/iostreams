# frozen_string_literal: true

require "java"

module IOStreams
  module Encrypted
    module Cipher
      # AES-256-GCM through the JDK's `javax.crypto`, which `IOStreams::Encrypted::Cipher` uses on JRuby, rather than
      # jruby-openssl's, which is about 15 times slower, and raises a Java `IllegalStateException` for encryption with
      # an IV of zeros, which the tag of a header uses.
      module Jdk
        # The name of the cipher in the JDK.
        TRANSFORMATION = "AES/GCM/NoPadding"

        # Returns [String] the ciphertext followed by its tag, see `Cipher.seal`. The JDK returns them together.
        def self.seal(key, iv, aad, plaintext)
          cipher = cipher(javax.crypto.Cipher::ENCRYPT_MODE, key, iv, aad)
          String.from_java_bytes(cipher.do_final(plaintext.to_java_bytes))
        end

        # Returns [String] the plaintext of the ciphertext followed by its tag, see `Cipher.open`. The JDK takes them
        # together.
        def self.open(key, iv, aad, sealed)
          cipher = cipher(javax.crypto.Cipher::DECRYPT_MODE, key, iv, aad)
          String.from_java_bytes(cipher.do_final(sealed.to_java_bytes))
        rescue javax.crypto.AEADBadTagException
          raise(Cipher.authentication_failure)
        end

        # Returns [javax.crypto.Cipher] a new cipher, ready to encrypt or decrypt.
        def self.cipher(mode, key, iv, aad)
          cipher = javax.crypto.Cipher.get_instance(TRANSFORMATION)
          cipher.init(
            mode,
            javax.crypto.spec.SecretKeySpec.new(key.to_java_bytes, "AES"),
            javax.crypto.spec.GCMParameterSpec.new(TAG_LENGTH * 8, iv.to_java_bytes)
          )
          cipher.update_aad(aad.to_java_bytes) unless aad.empty?
          cipher
        end
        private_class_method :cipher
      end
    end
  end
end
