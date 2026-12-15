# frozen_string_literal: true

require "openssl"

module IOStreams
  module Encrypted
    # An algorithm suite of version 2 of the message format: its ID, which the header holds, its name, whether it signs
    # each message, and the keys that it derives from the data key of a message and its message ID.
    #
    # Both suites encrypt with AES-256-GCM, and derive with HKDF-SHA512, salted with the message ID, both the key of the
    # frames and a commitment to the data key, which the header holds, so that a message decrypts with one data key
    # only. See framework/algorithm-suites.md and framework/transitive-requirements.md of the specification:
    # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/framework/algorithm-suites.md
    #
    # IOStreams writes COMMIT_KEY. COMMIT_KEY_ECDSA_P384, which the SDKs write by default, also signs each message with
    # ECDSA, which IOStreams does not verify: it is known so that a reader can name it when it refuses it.
    class Suite
      # The keys that a suite derives from a data key: the key that encrypts the frames and the tag of the header, and
      # the commitment to the data key, which the header holds.
      #
      # #inspect and #to_s show the frame key filtered, and so does `pp`, which uses #inspect. It is not a Data, whose
      # `pp`, #to_h and pattern matching would show or hand out the frame key.
      class Keys
        # Returns [String] the key of the frames and of the tag of the header, frozen.
        attr_reader :frame_key

        # Returns [String] the commitment to the data key, frozen.
        attr_reader :commitment

        def initialize(frame_key, commitment)
          @frame_key  = frame_key.freeze
          @commitment = commitment.freeze
          freeze
        end

        def inspect
          "#<#{self.class.name} frame_key=#{Utils::FILTERED} commitment=#{commitment.unpack1('H*')}>"
        end
        alias to_s inspect
      end

      # The number of bytes of a data key.
      DATA_KEY_LENGTH = 32

      # The number of bytes of a message ID, which salts each derivation.
      SALT_LENGTH = 32

      # The number of bytes of the commitment, which is the suite data of the header.
      COMMITMENT_LENGTH = 32

      # What derives the commitment, which is the same for every suite.
      COMMIT_INFO = "COMMITKEY".b.freeze

      # Returns [Integer] the ID of the suite, as the header holds it, such as 0x0478.
      attr_reader :id

      # Returns [String] the name of the suite in the AWS Encryption SDKs and CLI, such as
      # "AES_256_GCM_HKDF_SHA512_COMMIT_KEY".
      attr_reader :name

      def initialize(suite_id, name, signed:)
        @id          = suite_id
        @name        = name
        @signed      = signed
        @derive_info = [suite_id].pack("n") << "DERIVEKEY"
      end

      # Returns [true|false] whether the suite signs each message.
      def signed?
        @signed
      end

      # Returns [IOStreams::Encrypted::Suite::Keys] the key of the frames, and the commitment, derived from the data key
      # and the message ID.
      def derive(data_key, message_id)
        unless data_key.is_a?(String) && data_key.bytesize == DATA_KEY_LENGTH
          raise(ArgumentError, "A data key must be a String of #{DATA_KEY_LENGTH} bytes")
        end
        unless message_id.is_a?(String) && message_id.bytesize == SALT_LENGTH
          raise(ArgumentError, "A message ID must be a String of #{SALT_LENGTH} bytes")
        end

        Keys.new(hkdf(data_key, message_id, @derive_info), hkdf(data_key, message_id, COMMIT_INFO))
      end

      # Returns [String] the ID and the name of the suite, such as "0x0478 (AES_256_GCM_HKDF_SHA512_COMMIT_KEY)".
      def to_s
        format("0x%<id>04X (%<name>s)", id: id, name: name)
      end

      def inspect
        "#<#{self.class.name} #{self}>"
      end

      # Returns [IOStreams::Encrypted::Suite] the suite of the supplied ID, or nil when it is not a suite of version 2.
      def self.find(suite_id)
        ALL.find { |suite| suite.id == suite_id }
      end

      # Returns [String] 32 bytes that HKDF-SHA512 derives from the data key, salted with the message ID.
      def hkdf(data_key, message_id, info)
        ::OpenSSL::KDF.hkdf(data_key, salt: message_id, info: info, length: 32, hash: "SHA512")
      end
      private :hkdf

      # AES-256-GCM, HKDF-SHA512, key commitment, unsigned: the suite that IOStreams writes.
      COMMIT_KEY = Utils.shareable(new(0x0478, "AES_256_GCM_HKDF_SHA512_COMMIT_KEY", signed: false))

      # AES-256-GCM, HKDF-SHA512, key commitment, signed with ECDSA P-384: the default of the AWS Encryption SDKs.
      COMMIT_KEY_ECDSA_P384 = Utils.shareable(new(0x0578, "AES_256_GCM_HKDF_SHA512_COMMIT_KEY_ECDSA_P384", signed: true))

      # Every suite of version 2 of the message format.
      ALL = [COMMIT_KEY, COMMIT_KEY_ECDSA_P384].freeze
    end
  end
end
