# frozen_string_literal: true

require "openssl"

module IOStreams
  module Encrypted
    # The header of a message in version 2 of the message format, with framed content: its algorithm suite, message ID,
    # encryption context, wrapped data keys, frame length and the commitment to its data key, which it reads and
    # writes, and the tag that authenticates them with the key that its suite derives from the data key.
    #
    # Its body holds, in order, each integer unsigned and big-endian: the version, 2, in 1 byte; the ID of the suite in
    # 2 bytes; the message ID, 32 random bytes; the length of the serialized encryption context in 2 bytes, then the
    # context, see Context; the number of wrapped data keys in 2 bytes, then for each its provider ID, provider
    # information and ciphertext, each preceded by its length in 2 bytes, see WrappedKey; the content type, 2 for framed
    # content, in 1 byte; the frame length in 4 bytes; and the commitment of 32 bytes. Then the tag of 16 bytes, which
    # AES-256-GCM makes of no data, with the body as associated data and an IV of zeros. See data-format/
    # message-header.md of the specification:
    # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/data-format/message-header.md
    class Header
      # The version of the message format.
      VERSION = 2

      # The content type of framed content, the only one that IOStreams reads and writes.
      FRAMED = 2

      # The content type of content that is not framed, which IOStreams does not read.
      NONFRAMED = 1

      # The number of bytes of a message ID.
      MESSAGE_ID_LENGTH = 32

      # The most wrapped data keys that a header can hold, counted by an unsigned integer of 2 bytes.
      MAX_WRAPPED_KEYS = 65_535

      # The longest frame length, an unsigned integer of 4 bytes.
      MAX_FRAME_LENGTH = 0xFFFF_FFFF

      # The IV of the tag of a header.
      IV = ("\0" * Cipher::IV_LENGTH).b.freeze

      # Returns [IOStreams::Encrypted::Suite] the algorithm suite.
      attr_reader :suite

      # Returns [String] the message ID, 32 bytes.
      attr_reader :message_id

      # Returns [IOStreams::Encrypted::Context] the encryption context.
      attr_reader :context

      # Returns [Array<IOStreams::Encrypted::WrappedKey>] the wrapped data keys, frozen.
      attr_reader :wrapped_keys

      # Returns [Integer] the number of bytes of plaintext in each frame but the last.
      attr_reader :frame_length

      # Returns [String] the commitment to the data key, 32 bytes, see `IOStreams::Encrypted::Suite#derive`.
      attr_reader :commitment

      # Returns [String] the tag of a header that was read, 16 bytes, or nil for a header that was not, see #seal.
      attr_reader :tag

      # Returns [String] the body of the header, as binary, frozen, without its tag.
      attr_reader :body

      # Returns [IOStreams::Encrypted::Header] the header that the input starts with, with its tag, reading each field
      # in turn, and nothing after the tag.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt`, naming what is wrong, when the
      # input is empty, ends within the header, or holds a header that is not valid, or that IOStreams does not read:
      # another version of the message format, an algorithm suite of another version, content that is not framed, no
      # wrapped data keys or more than `max_wrapped_keys`, a frame length of 0, a provider ID that is not UTF-8 text, or
      # an encryption context that is not valid, see `IOStreams::Encrypted::Context.parse`.
      #
      # Parameters
      #   input: [#read]
      #     The IO that holds the message.
      #
      #   max_wrapped_keys: [Integer]
      #     The most wrapped data keys that are read, so that a header cannot make its reader hold more, since each one
      #     can be 192 KiB.
      #     Default: MAX_WRAPPED_KEYS, as many as a header can hold.
      def self.read(input, max_wrapped_keys: MAX_WRAPPED_KEYS)
        unless max_wrapped_keys.is_a?(Integer) && max_wrapped_keys.between?(1, MAX_WRAPPED_KEYS)
          raise(ArgumentError, "max_wrapped_keys must be an Integer from 1 to #{MAX_WRAPPED_KEYS}: #{max_wrapped_keys.inspect}")
        end

        fields = FieldReader.new(input, "The encrypted data")
        check_version(fields.uint8("the version of its header"))
        suite        = find_suite(fields.uint16("the algorithm suite of its header"))
        message_id   = fields.bytes(MESSAGE_ID_LENGTH, "the message ID of its header")
        context      = Context.parse(fields.sized("the encryption context of its header"))
        wrapped_keys = read_wrapped_keys(fields, max_wrapped_keys)
        check_content_type(fields.uint8("the content type of its header"))
        frame_length = fields.uint32("the frame length of its header")
        raise(Encrypted.corrupt("The frame length in the header of the encrypted data is 0")) if frame_length.zero?

        commitment = fields.bytes(Suite::COMMITMENT_LENGTH, "the key commitment of its header")
        tag        = fields.bytes(Cipher::TAG_LENGTH, "the authentication tag of its header")
        new(
          suite: suite, message_id: message_id, context: context, wrapped_keys: wrapped_keys,
          frame_length: frame_length, commitment: commitment, tag: tag
        )
      end

      # Raises for any version but VERSION.
      def self.check_version(version)
        return if version == VERSION

        if version == 1
          raise(Encrypted.corrupt("The encrypted data is in version 1 of the message format, which IOStreams does not read"))
        end

        raise(Encrypted.corrupt(format("The data is not encrypted data: its first byte, 0x%02X, is not a version", version)))
      end
      private_class_method :check_version

      # Returns [IOStreams::Encrypted::Suite] the suite of the ID.
      def self.find_suite(suite_id)
        Suite.find(suite_id) ||
          raise(Encrypted.corrupt(format("The algorithm suite 0x%04X in the header of the encrypted data is not one " \
                                         "of version 2 of the message format", suite_id)))
      end
      private_class_method :find_suite

      # Returns [Array<IOStreams::Encrypted::WrappedKey>] the wrapped data keys, once their number is known to be at
      # most the supplied number, each read as the data holds it.
      def self.read_wrapped_keys(fields, max_wrapped_keys)
        count = fields.uint16("the number of wrapped data keys in its header")
        raise(Encrypted.corrupt("The header of the encrypted data holds no wrapped data keys")) if count.zero?
        if count > max_wrapped_keys
          raise(Encrypted.corrupt("The header of the encrypted data holds #{count} wrapped data keys, more than the " \
                                  "#{max_wrapped_keys} that are read"))
        end

        (1..count).each_with_object([]) { |number, wrapped_keys| wrapped_keys << WrappedKey.read(fields, number) }
      end
      private_class_method :read_wrapped_keys

      # Raises for any content type but FRAMED.
      def self.check_content_type(content_type)
        return if content_type == FRAMED

        if content_type == NONFRAMED
          raise(Encrypted.corrupt("The encrypted data is not framed, content type 1, which IOStreams does not read"))
        end

        raise(Encrypted.corrupt("The content type #{content_type} in the header of the encrypted data is not one of the " \
                                "message format"))
      end
      private_class_method :check_content_type

      # Raises ArgumentError when a value is not valid, or does not fit its field.
      #
      # Parameters
      #   suite: [IOStreams::Encrypted::Suite]
      #     One of `IOStreams::Encrypted::Suite::ALL`.
      #
      #   message_id: [String]
      #     MESSAGE_ID_LENGTH random bytes, which no other message has.
      #
      #   context: [IOStreams::Encrypted::Context]
      #     The encryption context.
      #
      #   wrapped_keys: [Array<IOStreams::Encrypted::WrappedKey>]
      #     At least one, and at most MAX_WRAPPED_KEYS.
      #
      #   frame_length: [Integer]
      #     From 1 to MAX_FRAME_LENGTH.
      #
      #   commitment: [String]
      #     The commitment to the data key, of `IOStreams::Encrypted::Suite::COMMITMENT_LENGTH` bytes, that the suite
      #     derives with the message ID, see `IOStreams::Encrypted::Suite#derive`.
      #
      #   tag: [String]
      #     The tag of a header that was read, of `IOStreams::Encrypted::Cipher::TAG_LENGTH` bytes.
      #     Default: nil, for a header that is to be written, see #seal.
      def initialize(suite:, message_id:, context:, wrapped_keys:, frame_length:, commitment:, tag: nil)
        @suite        = check(suite, "suite", "one of IOStreams::Encrypted::Suite::ALL") { Suite::ALL.include?(suite) }
        @message_id   = bytes(message_id, MESSAGE_ID_LENGTH, "message_id")
        @context      = check(context, "context", "an IOStreams::Encrypted::Context") { context.is_a?(Context) }
        @wrapped_keys = check_wrapped_keys(wrapped_keys)
        @frame_length = check(frame_length, "frame_length", "an Integer from 1 to #{MAX_FRAME_LENGTH}") do
          frame_length.is_a?(Integer) && frame_length.between?(1, MAX_FRAME_LENGTH)
        end
        @commitment = bytes(commitment, Suite::COMMITMENT_LENGTH, "commitment")
        @tag        = tag.nil? ? nil : bytes(tag, Cipher::TAG_LENGTH, "tag")
        @body       = serialize
        freeze
      end

      # Returns [String] the header as it is written: its body followed by its tag, which it makes with the supplied
      # key.
      #
      # Parameters
      #   frame_key: [String]
      #     The key of the frames, which the suite derives from the data key with the message ID, together with the
      #     commitment, see `IOStreams::Encrypted::Suite#derive`.
      def seal(frame_key)
        @body + Cipher.seal(key: frame_key, iv: IV, aad: @body, plaintext: "")
      end

      # Returns [String] the key of the frames, which the suite derives from the supplied data key, once the commitment
      # in the header is shown to be the one to that data key, and the tag of the header verifies with that key, so that
      # neither the header nor the data key has been changed.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` when the data key is not of
      # `IOStreams::Encrypted::Suite::DATA_KEY_LENGTH` bytes, since a keyring unwrapped it from the message, or when the
      # commitment or the tag does not verify; and ArgumentError for a header that was not read, which has no tag, or a
      # data key that is not a String.
      #
      # Parameters
      #   data_key: [String]
      #     The data key of the message, of `IOStreams::Encrypted::Suite::DATA_KEY_LENGTH` bytes, which a keyring
      #     unwrapped from one of the wrapped data keys.
      def frame_key(data_key)
        raise(ArgumentError, "A header that was not read has no tag to verify") unless @tag
        raise(ArgumentError, "A data key must be a String, not a #{data_key.class}") unless data_key.is_a?(String)
        unless data_key.bytesize == Suite::DATA_KEY_LENGTH
          raise(Encrypted.corrupt("The data key of the encrypted data is #{data_key.bytesize} bytes, not the " \
                                  "#{Suite::DATA_KEY_LENGTH} of its algorithm suite"))
        end

        keys = suite.derive(data_key, message_id)
        unless ::OpenSSL.fixed_length_secure_compare(keys.commitment, commitment)
          raise(Encrypted.corrupt("The encrypted data was changed: the key commitment in its header is not the one to " \
                                  "its data key"))
        end

        Cipher.open(key: keys.frame_key, iv: IV, aad: @body, sealed: @tag)
        keys.frame_key
      end

      # Returns [Integer] the number of bytes of the header in a message: its body and then its tag, after which the frames
      # of the message start. The body of a header that was read is the bytes that it was read from, since each field
      # serializes as it was read, which the tag authenticates.
      def length
        @body.bytesize + Cipher::TAG_LENGTH
      end

      def inspect
        "#<#{self.class.name} suite=#{suite} frame_length=#{frame_length} context=#{context.to_h.inspect} " \
          "wrapped_keys=#{wrapped_keys.size}>"
      end

      private

      # Returns [String] the body of the header, frozen.
      def serialize
        body    = [VERSION, suite.id].pack("Cn") << message_id
        context = @context.serialize
        body << [context.bytesize].pack("n") << context << [wrapped_keys.size].pack("n")
        wrapped_keys.each { |wrapped_key| body << wrapped_key.serialize }
        body << [FRAMED, frame_length].pack("CN") << commitment
        body.freeze
      end

      # Returns the value when the block returns true, otherwise raises ArgumentError.
      def check(value, name, expected)
        return value if yield

        raise(ArgumentError, "The #{name} of a header must be #{expected}: #{value.inspect}")
      end

      # Returns [String] the value as frozen binary, when it is a String of the supplied number of bytes.
      def bytes(value, length, name)
        check(value, name, "a String of #{length} bytes") { value.is_a?(String) && value.bytesize == length }.b.freeze
      end

      # Returns [Array<IOStreams::Encrypted::WrappedKey>] a frozen copy of the wrapped data keys.
      def check_wrapped_keys(wrapped_keys)
        check(wrapped_keys, "wrapped_keys", "an Array of 1 to #{MAX_WRAPPED_KEYS} IOStreams::Encrypted::WrappedKey") do
          wrapped_keys.is_a?(Array) && wrapped_keys.size.between?(1, MAX_WRAPPED_KEYS) &&
            wrapped_keys.all?(WrappedKey)
        end.dup.freeze
      end
    end
  end
end
