# frozen_string_literal: true

require "stringio"

module IOStreams
  module Encrypted
    # The encryption context of a message: pairs of UTF-8 text, which are not secret, that are authenticated with the
    # message and passed to each keyring, such as `{"tenant" => "42"}`.
    #
    # Its serialization is the field of the header that holds it, and the associated data with which a raw AES keyring
    # wraps a data key: no bytes for an empty context, otherwise the number of pairs, then the key and the value of each
    # pair, each preceded by its length in bytes, as unsigned big-endian integers of 2 bytes, with the pairs in the order
    # of the bytes of their keys. See framework/structures.md#encryption-context of the specification:
    # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/framework/structures.md#encryption-context
    #
    # A context parsed from a message keeps the order of its pairs there, and serializes to the same bytes, since the
    # header's tag authenticates those bytes. Not every SDK has sorted by bytes: the JavaScript SDK sorted the keys by
    # locale, see https://github.com/aws/aws-encryption-sdk-javascript/issues/428, and the readers of the other SDKs
    # accept any order.
    class Context
      # The longest key, value and serialization, in bytes, which are counted by unsigned integers of 2 bytes.
      MAX_LENGTH = 65_535

      # The key of the pair that holds the public key of a signed message, which the format reserves, see
      # `IOStreams::Encrypted::Signature`.
      PUBLIC_KEY = "aws-crypto-public-key"

      # Returns [IOStreams::Encrypted::Context] the context of the supplied serialization, in the order of its pairs.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` when it is not a serialized
      # context: it ends within a pair, holds more bytes after its last pair, holds no pairs but is not empty, holds a
      # key twice, or a key or value that is not valid UTF-8.
      def self.parse(serialized)
        return new if serialized.empty?

        fields = FieldReader.new(StringIO.new(serialized), "The encryption context in the header")
        count  = fields.uint16("its number of pairs")
        raise(Encrypted.corrupt("The encryption context in the header holds no pairs, but is not empty")) if count.zero?

        pairs = {}
        count.times do |index|
          key   = text(fields.sized("the key of pair #{index + 1}"), "key of pair #{index + 1}")
          value = text(fields.sized("the value of pair #{index + 1}"), "value of pair #{index + 1}")
          if pairs.key?(key)
            raise(Encrypted.corrupt("The encryption context in the header holds the key #{Encrypted.quote(key)} twice"))
          end

          pairs[key] = value
        end
        raise(Encrypted.corrupt("The encryption context in the header holds more bytes after its last pair")) unless fields.eof?

        context = allocate
        context.__send__(:keep, pairs)
        context
      end

      # Returns [String] the bytes as UTF-8 text, frozen.
      def self.text(bytes, field)
        text = bytes.force_encoding(Encoding::UTF_8)
        unless text.valid_encoding?
          raise(Encrypted.corrupt("The #{field} of the encryption context in the header is not valid UTF-8"))
        end

        text.freeze
      end
      private_class_method :text

      # A context of the supplied pairs, which are kept in the order of the bytes of their keys.
      #
      # Raises ArgumentError when the pairs are not a Hash of Strings, a key or a value is not UTF-8 text, two keys are
      # the same text, or a key, a value or the serialization is longer than MAX_LENGTH bytes.
      #
      # Parameters
      #   pairs: [Hash<String, String>]
      #     The pairs of the context. Text in another encoding is converted to UTF-8, and binary is read as UTF-8.
      #     Default: {}, an empty context.
      def initialize(pairs = {})
        raise(ArgumentError, "An encryption context must be a Hash of Strings, not a #{pairs.class}") unless pairs.is_a?(Hash)

        texts = {}
        pairs.each do |key, value|
          key_text = utf8(key, "A key")
          raise(ArgumentError, "The encryption context holds the key #{key_text.inspect} twice") if texts.key?(key_text)

          texts[key_text] = utf8(value, "The value of #{key_text.inspect}")
        end
        keep(texts.sort_by { |key, _value| key.b }.to_h)
        return if @serialized.bytesize <= MAX_LENGTH

        raise(ArgumentError,
              "The encryption context takes #{@serialized.bytesize} bytes, more than the #{MAX_LENGTH} that a header holds")
      end

      # Returns [Hash<String, String>] the pairs, frozen, in the order of their serialization.
      def to_h
        @pairs
      end

      # Returns [String] the serialization, as binary, frozen.
      def serialize
        @serialized
      end

      # Returns [String] the public key that verifies the signature of a signed message, as the Base64 text that the
      # context holds under PUBLIC_KEY, or nil when it holds none.
      def public_key
        @pairs[PUBLIC_KEY]
      end

      # Returns [true|false] whether the context has no pairs.
      def empty?
        @pairs.empty?
      end

      # Returns [true|false] whether the other context holds the same pairs, in whichever order.
      def ==(other)
        other.is_a?(Context) && other.to_h == to_h
      end
      alias eql? ==

      def hash
        [Context, @pairs.sort].hash
      end

      def inspect
        "#<#{self.class.name} #{@pairs.inspect}>"
      end

      private

      # Keeps the pairs, in their order, and their serialization.
      def keep(pairs)
        @pairs      = pairs.freeze
        @serialized = String.new(encoding: Encoding::BINARY)
        unless pairs.empty?
          @serialized << [pairs.size].pack("n")
          pairs.each { |key, value| @serialized << sized(key) << sized(value) }
        end
        @serialized.freeze
        freeze
      end

      # Returns [String] the bytes of the text, preceded by their number, as binary.
      def sized(text)
        [text.bytesize].pack("n") << text.b
      end

      # Returns [String] the value as UTF-8 text, frozen.
      def utf8(value, name)
        unless value.is_a?(String)
          raise(ArgumentError, "#{name} of an encryption context must be a String, not a #{value.class}")
        end

        text = Encrypted.utf8(value)
        raise(ArgumentError, "#{name} of an encryption context is not valid UTF-8: #{value.inspect}") unless text
        return text if text.bytesize <= MAX_LENGTH

        raise(ArgumentError, "#{name} of an encryption context is #{text.bytesize} bytes as UTF-8, more than #{MAX_LENGTH}")
      end
    end
  end
end
