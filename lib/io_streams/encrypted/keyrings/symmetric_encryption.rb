# frozen_string_literal: true

module IOStreams
  module Encrypted
    module Keyrings
      # A keyring that wraps each data key with the ciphers that the symmetric-encryption gem is configured with, which
      # encrypt the files that `.enc` names, so that an application that moves from `.enc` files to `.encrypted` keeps
      # its keys: https://github.com/reidmorrison/symmetric-encryption
      #
      # It asks the gem's primary cipher to encrypt the data key, with a new random IV, no compression, and the gem's
      # own header, which names the version of the cipher, so that the gem chooses the cipher of that version to decrypt
      # it, among the primary and secondary ciphers that it is configured with. IOStreams never reads that header: the
      # gem writes and reads it.
      #
      # Its wrapped data key has the provider ID "symmetric-encryption", which no keyring of the AWS Encryption SDKs uses,
      # and as its provider information the version of the cipher that wrapped it, as decimal text, such as "3", which
      # only names the cipher in the message of a failure. Its ciphertext is what the gem returned.
      #
      # The wrapped data key is only as strong as the gem's cipher. The gem's default, AES-256-CBC, is not authenticated:
      # a wrapped data key that was changed either does not decrypt, so the reader raises MissingKey, or decrypts to
      # another data key, which the key commitment of the message rejects as Corrupt. Nor does it authenticate the
      # encryption context with the data key, as a raw AES keyring does, though the tag of the header still does.
      #
      # Only Ruby with the same Symmetric Encryption configuration unwraps the data keys that it wraps.
      #
      # It holds no key, since the gem holds them, and is frozen, so that it can be registered once and shared.
      class SymmetricEncryption
        # The provider ID of each data key that it wraps.
        PROVIDER_ID = "symmetric-encryption"

        # The provider information of a wrapped data key that names the version of a cipher: decimal text of 0 to 255.
        VERSION_TEXT = /\A(?:0|[1-9][0-9]{0,2})\z/

        # Returns [String] the cipher that the supplied wrapped data key names, its version, as text, or nil when it is
        # not a wrapped data key of a Symmetric Encryption keyring, see `IOStreams::Encrypted::Keyrings.identity`.
        def self.identity(wrapped_key)
          return unless wrapped_key.provider_id == PROVIDER_ID

          info = wrapped_key.provider_info
          return "a Symmetric Encryption cipher" unless info.match?(VERSION_TEXT) && info.to_i <= 255

          "the Symmetric Encryption cipher of version #{info}"
        end

        # Raises ArgumentError for any argument, since it wraps with the primary cipher that the gem is configured with,
        # LoadError when the `symmetric-encryption` gem is not installed, and `SymmetricEncryption::ConfigError` when it
        # has no cipher configured, such as before `SymmetricEncryption.load!`, so that each raises before a file opens.
        def initialize(**arguments)
          unless arguments.empty?
            raise(ArgumentError, "A Symmetric Encryption keyring takes no arguments, since it wraps with the primary " \
                                 "cipher that the symmetric-encryption gem is configured with: " \
                                 "#{arguments.keys.map(&:inspect).join(', ')}")
          end

          Utils.load_soft_dependency("symmetric-encryption", "the :symmetric_encryption keyring of .encrypted files")
          ::SymmetricEncryption.cipher
          freeze
        end

        # Returns [IOStreams::Encrypted::WrappedKey] the data key encrypted by the gem's primary cipher, with a new random
        # IV and the gem's header, which names the version of the cipher.
        #
        # Parameters
        #   data_key: [String]
        #     The data key of a message.
        #
        #   context: [IOStreams::Encrypted::Context]
        #     The encryption context of the message, which the gem's ciphers do not take.
        def wrap(data_key, _context)
          cipher = ::SymmetricEncryption.cipher
          WrappedKey.new(
            provider_id:   PROVIDER_ID,
            provider_info: cipher.version.to_s,
            ciphertext:    cipher.binary_encrypt(data_key, random_iv: true, compress: false, header: true)
          )
        end

        # Returns [String] the data key of the first of the wrapped data keys of this provider that the gem decrypts, with
        # the cipher of the version that its header names, to a data key of 32 bytes, or nil when none does. One that the
        # gem does not decrypt names the version of a cipher that is not configured, or was wrapped by a cipher of the
        # same version with other key material, or was changed.
        #
        # Raises `SymmetricEncryption::ConfigError` when the gem has no cipher configured.
        #
        # Parameters
        #   wrapped_keys: [Array<IOStreams::Encrypted::WrappedKey>]
        #     The wrapped data keys of a message.
        #
        #   context: [IOStreams::Encrypted::Context]
        #     The encryption context of the message, which the gem's ciphers do not take.
        def unwrap(wrapped_keys, _context)
          wrapped_keys.each do |wrapped_key|
            next unless wrapped_key.provider_id == PROVIDER_ID

            data_key = decrypt(wrapped_key.ciphertext)
            return data_key if data_key
          end
          nil
        end

        def inspect
          "#<#{self.class.name}>"
        end

        alias to_s inspect

        private

        # Returns [String] the data key that the gem decrypts the ciphertext to, frozen, or nil when it does not decrypt
        # it to 32 bytes.
        #
        # The gem's header names the cipher, as `SymmetricEncryption.decrypt` reads it, but without its encoding of the
        # ciphertext as text. Anyone can change a wrapped data key, which the gem does not check before it decrypts it, so
        # whatever it raises for one means that it does not decrypt it: such as `SymmetricEncryption::CipherError` for a
        # cipher that is not configured, `OpenSSL::Cipher::CipherError` for its padding, `ArgumentError` for its IV, or
        # `Zlib::Error` when it was changed to say that it is compressed. The gem raises
        # `SymmetricEncryption::ConfigError` for a setting of the application's instead.
        def decrypt(ciphertext)
          header = ::SymmetricEncryption::Header.new
          return if header.parse(ciphertext.dup).zero?

          data_key = header.cipher.binary_decrypt(ciphertext.dup)
          data_key.b.freeze if data_key.is_a?(String) && data_key.bytesize == Suite::DATA_KEY_LENGTH
        rescue ::SymmetricEncryption::ConfigError
          raise
        rescue StandardError
          nil
        end
      end
    end
  end
end
