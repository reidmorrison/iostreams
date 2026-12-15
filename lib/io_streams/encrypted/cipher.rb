# frozen_string_literal: true

module IOStreams
  module Encrypted
    # AES-256-GCM with associated data, which seals and opens one frame of a message, or makes and checks the tag of
    # its header, through the AES-GCM of the JDK on JRuby, see Jdk, and of OpenSSL otherwise, see Openssl, chosen as
    # the module loads.
    #
    # Each call uses a new cipher object, and calls `update` with no empty data: the JDK's cipher refuses to encrypt
    # twice with the same key and IV, and jruby-openssl's raises for an empty `update`.
    #
    # A tag that does not verify raises `IOStreams::Errors::StreamFailure` tagged as `IOStreams::Errors::Corrupt` on
    # both runtimes, with the exception of the library, OpenSSL's `OpenSSL::Cipher::AuthTagError` or the JDK's
    # `javax.crypto.AEADBadTagException`, as its cause. IOStreams raises its own exception, rather than tagging the
    # library's, since one library is Java's, whose exceptions must not reach a caller, so that a caller rescues the
    # same class on each runtime.
    module Cipher
      # The number of bytes of an AES-256 key.
      KEY_LENGTH = 32

      # The number of bytes of an IV.
      IV_LENGTH = 12

      # The number of bytes of an authentication tag.
      TAG_LENGTH = 16

      autoload :Jdk,     "io_streams/encrypted/cipher/jdk"
      autoload :Openssl, "io_streams/encrypted/cipher/openssl"

      # The AES-GCM of this Ruby: the JDK's on JRuby, since jruby-openssl's is about 15 times slower, and refuses to
      # encrypt with an IV of zeros, which the tag of a header uses; OpenSSL's otherwise.
      LIBRARY = defined?(JRuby) ? Jdk : Openssl

      # Returns [String] the ciphertext of the plaintext followed by its tag of TAG_LENGTH bytes, as binary: only the
      # tag for an empty plaintext.
      #
      # Parameters
      #   key: [String]
      #     The AES-256 key, of KEY_LENGTH bytes.
      #
      #   iv: [String]
      #     The IV, of IV_LENGTH bytes, which must never be used twice with the same key.
      #
      #   aad: [String]
      #     The associated data, which the tag authenticates, but which is not encrypted.
      #
      #   plaintext: [String]
      #     The data to encrypt.
      def self.seal(key:, iv:, aad:, plaintext:)
        check(key, iv, aad, plaintext)
        LIBRARY.seal(key, iv, aad, plaintext)
      end

      # Returns [String] the plaintext of the supplied ciphertext and tag, as binary, once the tag verifies.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` when the tag does not verify,
      # because the ciphertext, the tag, the IV or the associated data is not the one that was sealed with the key, or
      # when `sealed` is shorter than a tag.
      #
      # Parameters
      #   key:, iv:, aad: [String]
      #     As they were sealed with, see .seal.
      #
      #   sealed: [String]
      #     The ciphertext followed by its tag, as .seal returns them.
      def self.open(key:, iv:, aad:, sealed:)
        check(key, iv, aad, sealed)
        raise(authentication_failure) if sealed.bytesize < TAG_LENGTH

        LIBRARY.open(key, iv, aad, sealed)
      end

      # Returns [IOStreams::Errors::StreamFailure] the failure for a tag that does not verify, tagged as
      # `IOStreams::Errors::Corrupt`, which each library raises.
      def self.authentication_failure
        Encrypted.corrupt("The encrypted data was changed or damaged: its authentication tag does not verify")
      end

      # Raises ArgumentError for a key or an IV of another length, which the JDK would otherwise take as AES-128 or
      # AES-192, or for a value that is not a String.
      def self.check(key, iv, aad, data)
        unless key.is_a?(String) && key.bytesize == KEY_LENGTH
          raise(ArgumentError, "An AES-256 key must be a String of #{KEY_LENGTH} bytes")
        end
        raise(ArgumentError, "An IV must be a String of #{IV_LENGTH} bytes") unless iv.is_a?(String) && iv.bytesize == IV_LENGTH
        raise(ArgumentError, "The associated data must be a String, not #{aad.class}") unless aad.is_a?(String)
        raise(ArgumentError, "The data must be a String, not #{data.class}") unless data.is_a?(String)
      end
      private_class_method :check
    end
  end
end
