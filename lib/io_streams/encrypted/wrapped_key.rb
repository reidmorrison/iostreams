# frozen_string_literal: true

module IOStreams
  module Encrypted
    WrappedKey = Data.define(:provider_id, :provider_info, :ciphertext)

    # A data key as a keyring wraps it, which the header of a message holds, one for each keyring that wraps the data
    # key: the ID of the provider of the keyring's key, such as the namespace of a raw AES keyring, or "aws-kms", the
    # provider's information about the key, such as the name of a raw AES key and the IV that wrapped the data key, or
    # the ARN of a KMS key, and the ciphertext of the data key. A keyring makes it from a data key, and finds its own
    # among those of a header by their provider ID and information. The header holds each one as it serializes, and
    # asks it to read itself, but never looks inside it. See framework/structures.md#encrypted-data-key of the
    # specification:
    # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/framework/structures.md#encrypted-data-key
    #
    # Its serialization holds its provider ID, provider information and ciphertext, in that order, each preceded by its
    # length in bytes, an unsigned big-endian integer of 2 bytes.
    #
    # Its values are frozen: the provider ID as UTF-8 text, and the provider information and ciphertext as binary.
    class WrappedKey
      # The longest value, in bytes, which the header counts with an unsigned integer of 2 bytes.
      MAX_LENGTH = 65_535

      # Returns [IOStreams::Encrypted::WrappedKey] the wrapped data key that the fields of a header hold next.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` when the data ends within it,
      # or its provider ID is not valid UTF-8.
      #
      # Parameters
      #   fields: [IOStreams::Encrypted::FieldReader]
      #     The fields of the header of the encrypted data.
      #
      #   number: [Integer]
      #     Which wrapped data key of the header it is, from 1, to name it in the message of a failure.
      def self.read(fields, number)
        name        = "wrapped data key #{number}"
        provider_id = Encrypted.utf8(fields.sized("the provider ID of #{name} in its header"))
        unless provider_id
          raise(Encrypted.corrupt("The provider ID of #{name} in the header of the encrypted data is not valid UTF-8"))
        end

        new(
          provider_id:   provider_id,
          provider_info: fields.sized("the provider information of #{name} in its header"),
          ciphertext:    fields.sized("the ciphertext of #{name} in its header")
        )
      end

      # Raises ArgumentError when a value is not a String, or is longer than MAX_LENGTH bytes, or the provider ID is not
      # UTF-8 text.
      #
      # Parameters
      #   provider_id: [String]
      #     The ID of the provider of the keyring's key, as text, converted to UTF-8, or binary read as UTF-8.
      #
      #   provider_info: [String]
      #     The provider's information about the key, as bytes.
      #
      #   ciphertext: [String]
      #     The wrapped data key, as bytes.
      def initialize(provider_id:, provider_info:, ciphertext:)
        super(
          provider_id:   utf8(provider_id),
          provider_info: binary(provider_info, "provider_info"),
          ciphertext:    binary(ciphertext, "ciphertext")
        )
      end

      # Returns [String] the serialization, as binary, which .read reads back.
      def serialize
        [provider_id, provider_info, ciphertext].each_with_object(String.new(encoding: Encoding::BINARY)) do |value, data|
          data << [value.bytesize].pack("n") << value.b
        end
      end

      private

      # Returns [String] the provider ID as frozen UTF-8 text.
      def utf8(value)
        binary(value, "provider_id")
        text = Encrypted.utf8(value)
        raise(ArgumentError, "The provider_id of a wrapped key is not valid UTF-8: #{value.inspect}") unless text
        return text if text.bytesize <= MAX_LENGTH

        raise(ArgumentError, "The provider_id of a wrapped key is #{text.bytesize} bytes as UTF-8, more than #{MAX_LENGTH}")
      end

      # Returns [String] the value as frozen binary.
      def binary(value, name)
        raise(ArgumentError, "The #{name} of a wrapped key must be a String, not a #{value.class}") unless value.is_a?(String)
        if value.bytesize > MAX_LENGTH
          raise(ArgumentError, "The #{name} of a wrapped key is #{value.bytesize} bytes, more than #{MAX_LENGTH}")
        end

        value.b.freeze
      end
    end
  end
end
