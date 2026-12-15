# frozen_string_literal: true

require "securerandom"

module IOStreams
  module Encrypted
    module Keyrings
      # A keyring that wraps each data key with an AES-256 key that the application holds, as the raw AES keyring of the
      # AWS Encryption SDKs does, so that each of them unwraps the data keys that it wraps, and the reverse, given the
      # same namespace, name and key. See framework/raw-aes-keyring.md of the specification:
      # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/framework/raw-aes-keyring.md
      #
      # Its wrapped data key has the namespace as its provider ID, and as its provider information the name of the key,
      # the length of its tag in bits, 128, and of its IV in bytes, 12, each as an unsigned big-endian integer of 4
      # bytes, then a random IV. Its ciphertext is that of the data key followed by its tag, sealed with AES-256-GCM, the
      # IV, and the serialized encryption context as associated data, so that a data key is unwrapped only with the
      # context of its message.
      #
      # It is frozen, and its #inspect does not show the key, so that it can be registered once and shared, also by
      # Ractors.
      class RawAes
        # The number of bytes of a key, of which the AWS SDKs also take 16 or 24: IOStreams takes only 32, for AES-256,
        # which a later release can relax to read data keys wrapped with a smaller key.
        KEY_LENGTH = 32

        # The length of the tag in bits, and of the IV in bytes, as the provider information holds them.
        TAG_AND_IV_LENGTHS = [Cipher::TAG_LENGTH * 8, Cipher::IV_LENGTH].pack("NN").freeze

        # The number of bytes of the provider information that follow the name of the key.
        INFO_SUFFIX_LENGTH = TAG_AND_IV_LENGTHS.bytesize + Cipher::IV_LENGTH

        # The start of the provider ID of an AWS KMS keyring, which a namespace cannot have, so that no other keyring
        # takes its wrapped data keys for those of a KMS key.
        KMS_PROVIDER_PREFIX = "aws-kms"

        # Returns [String] a new key: 32 random bytes as Base64, 44 characters, see `IOStreams.generate_key`.
        def self.generate_key
          [SecureRandom.random_bytes(KEY_LENGTH)].pack("m0")
        end

        # Returns [String] the raw AES key that the supplied wrapped data key names, its name and namespace, as text, or
        # nil when it is not a wrapped data key of a raw AES keyring, see `IOStreams::Encrypted::Keyrings.identity`.
        def self.identity(wrapped_key)
          name = key_name(wrapped_key.provider_info)
          "the raw AES key #{Keyrings.quote(name)} of namespace #{Keyrings.quote(wrapped_key.provider_id)}" if name
        end

        # Returns [String] the name of the key that the provider information of a wrapped data key holds, as UTF-8
        # text, or nil when it is not the provider information of a raw AES keyring.
        def self.key_name(info)
          length = info.bytesize - INFO_SUFFIX_LENGTH
          return unless length.positive? && info.byteslice(length, TAG_AND_IV_LENGTHS.bytesize) == TAG_AND_IV_LENGTHS

          Encrypted.utf8(info.byteslice(0, length))
        end
        private_class_method :key_name

        # Returns [String] the namespace of the key, which is the provider ID of the data keys that it wraps.
        attr_reader :namespace

        # Returns [String] the name of the key within its namespace.
        attr_reader :name

        # Raises ArgumentError for a namespace or a name that is not UTF-8 text, or is empty, a namespace that starts
        # with "aws-kms", or a key that is not the Base64 text of 32 bytes. The message never shows the key.
        #
        # Parameters
        #   namespace: [String]
        #     The namespace of the key, such as the name of the application, which other languages supply as the key
        #     namespace, or provider ID, of their raw AES keyring.
        #
        #   name: [String]
        #     The name of the key within its namespace, which names this key forever, such as "files-2026-12", since
        #     every message that it wraps a data key of holds it: give a new key a new name.
        #
        #   key: [String]
        #     The key, as the Base64 text of 32 random bytes, such as `IOStreams.generate_key` returns, held where the
        #     application keeps its secrets.
        def initialize(namespace:, name:, key:)
          @namespace = text(namespace, "namespace", WrappedKey::MAX_LENGTH)
          if @namespace.start_with?(KMS_PROVIDER_PREFIX)
            raise(ArgumentError, "The namespace of a raw AES keyring cannot start with #{KMS_PROVIDER_PREFIX.inspect}, " \
                                 "the provider ID of AWS KMS keys: #{@namespace.inspect}")
          end

          @name        = text(name, "name", WrappedKey::MAX_LENGTH - INFO_SUFFIX_LENGTH)
          @info_prefix = (@name.b + TAG_AND_IV_LENGTHS).freeze
          @key         = decode(key)
          freeze
        end

        # Returns [IOStreams::Encrypted::WrappedKey] the data key wrapped with the key, with a new random IV, and the
        # serialized encryption context as associated data.
        #
        # Parameters
        #   data_key: [String]
        #     The data key of a message.
        #
        #   context: [IOStreams::Encrypted::Context]
        #     The encryption context of the message.
        def wrap(data_key, context)
          iv = SecureRandom.random_bytes(Cipher::IV_LENGTH)
          WrappedKey.new(
            provider_id:   @namespace,
            provider_info: @info_prefix + iv,
            ciphertext:    Cipher.seal(key: @key, iv: iv, aad: context.serialize, plaintext: data_key)
          )
        end

        # Returns [String] the data key of the first of the wrapped data keys that is this keyring's own, by its
        # namespace and name, and that unwraps with the key and the serialized encryption context, or nil when none
        # does. A wrapped data key that names this key but does not unwrap was wrapped with other key material under the
        # same name, or was changed, or belongs to a message whose encryption context was changed.
        #
        # Parameters
        #   wrapped_keys: [Array<IOStreams::Encrypted::WrappedKey>]
        #     The wrapped data keys of a message.
        #
        #   context: [IOStreams::Encrypted::Context]
        #     The encryption context of the message.
        def unwrap(wrapped_keys, context)
          wrapped_keys.each do |wrapped_key|
            next unless own?(wrapped_key)

            iv = wrapped_key.provider_info.byteslice(-Cipher::IV_LENGTH, Cipher::IV_LENGTH)
            begin
              return Cipher.open(key: @key, iv: iv, aad: context.serialize, sealed: wrapped_key.ciphertext)
            rescue Errors::Corrupt
              next
            end
          end
          nil
        end

        def inspect
          "#<#{self.class.name} namespace=#{@namespace.inspect} name=#{@name.inspect}>"
        end

        alias to_s inspect

        private

        # Returns [true|false] whether the wrapped data key names this keyring's key.
        def own?(wrapped_key)
          info = wrapped_key.provider_info
          wrapped_key.provider_id == @namespace && info.bytesize == @info_prefix.bytesize + Cipher::IV_LENGTH &&
            info.start_with?(@info_prefix)
        end

        # Returns [String] the value as frozen UTF-8 text.
        def text(value, name, max_length)
          text = Encrypted.utf8(value) if value.is_a?(String)
          unless text && !text.empty?
            raise(ArgumentError, "The #{name} of a raw AES keyring must be UTF-8 text that is not empty: #{value.inspect}")
          end
          return text if text.bytesize <= max_length

          raise(ArgumentError, "The #{name} of a raw AES keyring is #{text.bytesize} bytes as UTF-8, more than #{max_length}")
        end

        # Returns [String] the key that the Base64 text holds, frozen.
        def decode(key)
          bytes = base64(key)
          return bytes.freeze if bytes&.bytesize == KEY_LENGTH

          found =
            if !key.is_a?(String) then "a #{key.class}"
            elsif bytes.nil? then "text that is not Base64"
            else "the Base64 text of #{bytes.bytesize} bytes"
            end
          raise(ArgumentError, "The key of a raw AES keyring must be the Base64 text of #{KEY_LENGTH} random bytes, " \
                               "such as IOStreams.generate_key returns, not #{found}")
        end

        # Returns [String] the bytes of the Base64 text, or nil when it is not Base64 text.
        def base64(key)
          key.unpack1("m0") if key.is_a?(String) && key.ascii_only?
        rescue ::ArgumentError
          nil
        end
      end
    end
  end
end
