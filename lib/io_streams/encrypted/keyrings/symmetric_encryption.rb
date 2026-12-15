# frozen_string_literal: true

require "securerandom"

module IOStreams
  module Encrypted
    module Keyrings
      # A keyring that wraps each data key with the ciphers that the symmetric-encryption gem is configured with, which
      # encrypt the files that `.enc` names, so that an application that moves from `.enc` files to `.encrypted` keeps
      # its keys: https://github.com/reidmorrison/symmetric-encryption
      #
      # It asks the gem's primary cipher to encrypt the data key, followed by MARKER, with a new random IV, no
      # compression, and the gem's own header, which names the version of the cipher, so that the gem chooses the cipher
      # of that version to decrypt it, among the primary and secondary ciphers that it is configured with. IOStreams
      # never reads that header: the gem writes and reads it. The gem's header can also name a key, a cipher or
      # compression, which the gem obeys, and anyone can write a wrapped data key, so it unwraps only a header of the
      # form that it writes, as the gem reports it.
      #
      # Its wrapped data key has the provider ID "symmetric-encryption", which no keyring of the AWS Encryption SDKs uses,
      # and as its provider information the version of the cipher that wrapped it, as decimal text, such as "3", which
      # only names the cipher in the message of a failure. Its ciphertext is what the gem returned.
      #
      # The wrapped data key is only as strong as the gem's cipher. The gem's default, AES-256-CBC, is not authenticated:
      # a wrapped data key that was changed either does not decrypt, so the reader raises MissingKey, or decrypts to
      # another data key, which the key commitment of the message rejects as Corrupt. AES-256-GCM, which
      # symmetric-encryption 5 is the first to decrypt, and generates new keys for, is authenticated: a wrapped data key
      # that was changed does not decrypt. The application's other ciphertexts of the same keys are told apart by MARKER,
      # which stops the gem's ciphertext of a value that the application encrypted, such as an attribute of a record,
      # from serving as the wrapped data key of a message that anyone could write. That leaves, under either cipher, its
      # ciphertext of a value that ends in MARKER, which only binary data can, and under a cipher in a stream mode, such
      # as aes-256-cfb, its ciphertexts of a few values that someone knows. Nor does it authenticate the encryption
      # context with the data key, as a raw AES keyring does, though the tag of the header still does.
      #
      # Only Ruby with the same Symmetric Encryption configuration unwraps the data keys that it wraps.
      #
      # It holds no key, since the gem holds them, and is frozen, so that it can be registered once and shared.
      class SymmetricEncryption
        # The provider ID of each data key that it wraps.
        PROVIDER_ID = "symmetric-encryption"

        # The provider information of a wrapped data key that names the version of a cipher: decimal text of 0 to 255.
        VERSION_TEXT = /\A(?:0|[1-9][0-9]{0,2})\z/

        # The 16 bytes that follow the data key in what the gem encrypts, a block of AES, which tell its ciphertext apart
        # from the gem's ciphertexts of the application's own values: no UTF-8 text holds them, since it never holds the
        # bytes 0xFF and 0xFE. They follow the data key, since a cipher in the gem's default mode, CBC, lets anyone who
        # knows the first block of a value change it, by changing the IV, but not a later one.
        MARKER = "\xFF\xFEIOStreams key\x00".b.freeze

        # The number of bytes that the gem encrypts for each data key.
        WRAPPED_LENGTH = Suite::DATA_KEY_LENGTH + MARKER.bytesize

        # The most bytes of a wrapped data key that the gem is asked to decrypt, a few times the length of what it
        # returns for one, so that a header that nests the gem's headers, each naming a key, cannot exhaust the stack.
        MAX_CIPHERTEXT_LENGTH = 256

        # Returns [String] the cipher that the supplied wrapped data key names, its version, as text, or nil when it is
        # not a wrapped data key of a Symmetric Encryption keyring, see `IOStreams::Encrypted::Keyrings.identity`.
        def self.identity(wrapped_key)
          return unless wrapped_key.provider_id == PROVIDER_ID

          info = wrapped_key.provider_info
          return "a Symmetric Encryption cipher" unless info.match?(VERSION_TEXT) && info.to_i <= 255

          "the Symmetric Encryption cipher of version #{info.to_i}"
        end

        # Raises ArgumentError for any argument, since it wraps with the primary cipher that the gem is configured with,
        # and when that cipher does not decrypt what it encrypts, see #wrap, LoadError when the `symmetric-encryption`
        # gem is not installed, and `SymmetricEncryption::ConfigError` when it has no cipher configured, such as before
        # `SymmetricEncryption.load!`, so that each raises before a file opens.
        def initialize(**arguments)
          unless arguments.empty?
            raise(ArgumentError, "A Symmetric Encryption keyring takes no arguments, since it wraps with the primary " \
                                 "cipher that the symmetric-encryption gem is configured with: " \
                                 "#{arguments.keys.map(&:inspect).join(', ')}")
          end

          # Loads the gem as `.enc` does, only its core, which holds its ciphers and their header, and only when the
          # application has not loaded it.
          ::IOStreams::SymmetricEncryption.load_gem(purpose: "the :symmetric_encryption keyring of .encrypted files")
          encrypt(::SymmetricEncryption.cipher, SecureRandom.random_bytes(Suite::DATA_KEY_LENGTH))
          freeze
        end

        # Returns [IOStreams::Encrypted::WrappedKey] the data key encrypted by the gem's primary cipher, with a new random
        # IV and the gem's header, which names the version of the cipher.
        #
        # Raises ArgumentError when the gem does not decrypt the data key that its primary cipher encrypted, such as
        # with aes-256-gcm in symmetric-encryption 4.6, which does not keep the tag of the cipher, so that no message is
        # written that cannot be read.
        #
        # Raises `SymmetricEncryption::ConfigError`, tagged as `IOStreams::Errors::MissingKey`, as #unwrap does, when the
        # gem has no cipher configured, which, since .new raises it untagged before a file opens, means that the
        # application removed the gem's ciphers after it built the keyring.
        #
        # Parameters
        #   data_key: [String]
        #     The data key of a message.
        #
        #   context: [IOStreams::Encrypted::Context]
        #     The encryption context of the message, which the gem's ciphers do not take.
        def wrap(data_key, _context)
          cipher = primary_cipher
          WrappedKey.new(provider_id: PROVIDER_ID, provider_info: cipher.version.to_s, ciphertext: encrypt(cipher, data_key))
        end

        # Returns [String] the data key of the first of the wrapped data keys of this provider that the gem decrypts, with
        # the cipher of the version that its header names, to a data key followed by MARKER, or nil when none does. One
        # that the gem does not decrypt names the version of a cipher that is not configured, or was wrapped by a cipher
        # of the same version with other key material, or was changed, or is the gem's ciphertext of another value.
        #
        # Raises `SymmetricEncryption::ConfigError`, tagged as `IOStreams::Errors::MissingKey`, when the gem has no
        # cipher configured to decrypt one of them with, but not the `SymmetricEncryption::UnknownVersionError`, a
        # `ConfigError`, of symmetric-encryption 5 for a version that is not configured, which only means that the data
        # key is not one that it unwraps. Raises any exception that the gem does not raise for a ciphertext that it does
        # not decrypt, see #decrypt. One whose ciphertext is longer than MAX_CIPHERTEXT_LENGTH, so that it is not one that
        # this keyring wrote, is skipped without asking the gem.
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

        # Returns [SymmetricEncryption::Cipher] the primary cipher of the gem, which wraps each data key.
        #
        # Raises `SymmetricEncryption::ConfigError`, tagged as `IOStreams::Errors::MissingKey`, when the gem has no
        # cipher configured, a key that is missing, so that writing raises the same kind of failure as reading.
        def primary_cipher
          ::SymmetricEncryption.cipher
        rescue ::SymmetricEncryption::ConfigError => e
          raise(Errors::MissingKey.tag(e))
        end

        # Returns [String] the data key, followed by MARKER, encrypted by the cipher, once the gem decrypts it back.
        def encrypt(cipher, data_key)
          ciphertext = cipher.binary_encrypt(data_key + MARKER, random_iv: true, compress: false, header: true)
          return ciphertext if decrypt(ciphertext) == data_key

          raise(ArgumentError, "The primary cipher of Symmetric Encryption, of version #{cipher.version}, does not " \
                               "decrypt the data key that it encrypts, so that no file that it wraps could be read: " \
                               "configure a cipher that the symmetric-encryption gem decrypts, such as aes-256-cbc")
        end

        # Returns [String] the data key that the gem decrypts the ciphertext to, frozen, or nil when it does not decrypt
        # it to a data key followed by MARKER.
        #
        # The gem's header names the cipher, as `SymmetricEncryption.decrypt` reads it, but without its encoding of the
        # ciphertext as text. Anyone can change a wrapped data key, which the gem does not check before it decrypts it, so
        # an exception that the gem raises for a ciphertext that it does not decrypt means that it is not a data key of
        # this keyring, see #undecryptable?. The gem raises `SymmetricEncryption::ConfigError` when the application has
        # configured no cipher at all, a key that is missing. Any other exception is raised as it is, rather than taken
        # for a data key that is not this keyring's, such as `Ractor::IsolationError` in a Ractor other than the main one,
        # which cannot read the gem's ciphers, or a `NoMethodError` once the gem no longer has a method that it calls.
        def decrypt(ciphertext)
          return if ciphertext.bytesize > MAX_CIPHERTEXT_LENGTH

          header = ::SymmetricEncryption::Header.new
          return if header.parse(ciphertext.dup).zero? || !written_form?(header)

          plaintext = header.cipher.binary_decrypt(ciphertext.dup)
          return unless plaintext.is_a?(String)

          plaintext = plaintext.b
          return unless plaintext.bytesize == WRAPPED_LENGTH && plaintext.end_with?(MARKER)

          plaintext.byteslice(0, Suite::DATA_KEY_LENGTH).freeze
        rescue StandardError => e
          return if undecryptable?(e)
          raise(Errors::MissingKey.tag(e)) if e.is_a?(::SymmetricEncryption::ConfigError)

          raise
        end

        # Returns [true|false] whether the gem's header is of the form that #wrap has the gem write: with an IV, and
        # without a key, a cipher name or compression, which would have the gem decrypt with a key or a cipher that the
        # header chose, rather than with the cipher of its version, or decompress what it decrypts.
        #
        # symmetric-encryption 5 also writes an auth tag, for an authenticated cipher, such as aes-256-gcm, which it
        # checks is the cipher of the header's version, and checks the tag as it decrypts. Its header can also hold the
        # chunk size of a stream, which is not the form of a single value. symmetric-encryption 4 reads an auth tag, but
        # never checks it, so with it the header has none.
        def written_form?(header)
          return false if header.iv.nil? || !header.key.nil? || !header.cipher_name.nil? || header.compressed?
          return header.auth_tag.nil? unless symmetric_encryption5?

          header.chunk_size.nil?
        end

        # Returns [true|false] whether the gem raised the exception for a ciphertext that it does not decrypt: one that
        # was changed, cut short, or encrypted with a key or a version of a cipher that it is not configured with, or
        # that is not one of its ciphertexts at all.
        #
        # symmetric-encryption 5 raises `SymmetricEncryption::DecryptionError` for one, and
        # `SymmetricEncryption::UnknownVersionError` for one whose header names the version of a cipher that is not
        # configured. symmetric-encryption 4 raises its own exception only for a version that is not configured, and
        # lets through those of OpenSSL, Zlib and Ruby for the rest, see #undecryptable_by_4?.
        def undecryptable?(exception)
          return undecryptable_by_4?(exception) unless symmetric_encryption5?

          exception.is_a?(::SymmetricEncryption::DecryptionError) ||
            exception.is_a?(::SymmetricEncryption::UnknownVersionError)
        end

        # Returns [true|false] whether symmetric-encryption 4 raised the exception for a ciphertext that it does not
        # decrypt. It raises `SymmetricEncryption::CipherError`, which 5 deprecates, for a version that is not
        # configured, and lets through the exceptions of OpenSSL, such as `OpenSSL::Cipher::CipherError` for its padding,
        # `ArgumentError` for its IV, and before version 4 of the openssl gem, a `RuntimeError` for the name of a cipher
        # that it does not support, which a key in the header names in a header of its own, since the gem decrypts that
        # key as it reads the header; of Zlib for such a key that is compressed; and of Ruby for a header whose fields run
        # past the end of the data, a `TypeError`, or the `NoMethodError` of a method of nil.
        def undecryptable_by_4?(exception)
          case exception
          when ::SymmetricEncryption::CipherError, ::OpenSSL::Cipher::CipherError, ::Zlib::Error, ::ArgumentError, ::TypeError
            true
          when ::NoMethodError
            nil_receiver?(exception)
          else
            # Only the RuntimeError itself, not a subclass of it, such as `Ractor::IsolationError`.
            exception.instance_of?(::RuntimeError) && exception.message.start_with?("unsupported cipher algorithm")
          end
        end

        # Returns [true|false] whether the gem is symmetric-encryption 5 or later, which added
        # `SymmetricEncryption::DecryptionError`, so that it raises it, or `UnknownVersionError`, for each ciphertext that
        # it does not decrypt, and checks the auth tag of a header.
        def symmetric_encryption5?
          ::SymmetricEncryption.const_defined?(:DecryptionError, false)
        end

        # Returns [true|false] whether the NoMethodError is of a method of nil, which symmetric-encryption 4 calls for a
        # field of its header that is past the end of the data, rather than of a method that the gem lacks.
        def nil_receiver?(exception)
          exception.receiver.nil?
        rescue ::ArgumentError
          # A NoMethodError raised without a receiver.
          false
        end
      end
    end
  end
end
