# frozen_string_literal: true

require "openssl"

module IOStreams
  module Encrypted
    module Cipher
      # AES-256-GCM through Ruby's openssl, which `IOStreams::Encrypted::Cipher` uses on MRI.
      module Openssl
        # The name of the cipher in OpenSSL.
        NAME = "aes-256-gcm"

        # Returns [String] the ciphertext followed by its tag, see `Cipher.seal`.
        def self.seal(key, iv, aad, plaintext)
          cipher           = ::OpenSSL::Cipher.new(NAME).encrypt
          cipher.key       = key
          cipher.iv        = iv
          cipher.auth_data = aad unless aad.empty?
          sealed           = plaintext.empty? ? String.new(encoding: Encoding::BINARY) : cipher.update(plaintext)
          sealed << cipher.final << cipher.auth_tag(TAG_LENGTH)
        end

        # Returns [String] the plaintext of the ciphertext followed by its tag, see `Cipher.open`.
        def self.open(key, iv, aad, sealed)
          length           = sealed.bytesize - TAG_LENGTH
          cipher           = ::OpenSSL::Cipher.new(NAME).decrypt
          cipher.key       = key
          cipher.iv        = iv
          cipher.auth_tag  = sealed.byteslice(length, TAG_LENGTH)
          cipher.auth_data = aad unless aad.empty?
          plaintext        = length.zero? ? String.new(encoding: Encoding::BINARY) : cipher.update(sealed.byteslice(0, length))
          plaintext << cipher.final
        rescue ::OpenSSL::Cipher::CipherError
          raise(Cipher.authentication_failure)
        end
      end
    end
  end
end
