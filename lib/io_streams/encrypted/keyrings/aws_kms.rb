# frozen_string_literal: true

module IOStreams
  module Encrypted
    module Keyrings
      # A keyring that wraps each data key with a key of AWS Key Management Service (KMS), as the AWS KMS keyring of the
      # AWS Encryption SDKs does, so that each of them, and the AWS Encryption CLI, unwraps the data keys that it wraps,
      # and the reverse, given the same key. See framework/aws-kms/aws-kms-keyring.md of the specification:
      # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/framework/aws-kms/aws-kms-keyring.md
      #
      # IOStreams generates each data key itself, so the keyring asks KMS to encrypt it, with `Encrypt`, rather than to
      # generate one, and to decrypt it, with `Decrypt`: one request for each message written or read. Each request
      # supplies the encryption context of the message as its KMS encryption context, which KMS authenticates with the
      # data key, so that a data key is unwrapped only with the context of its message, and which CloudTrail records,
      # and a key policy can require.
      #
      # Its wrapped data key has "aws-kms" as its provider ID, the ARN of the key that KMS answers with as its provider
      # information, and as its ciphertext the ciphertext that KMS answers with. KMS answers with the ARN of the key
      # whichever identifier the request named it by, such as an alias, so a keyring unwraps only the data keys of a
      # message when it names its key by that ARN, as the specification says.
      #
      # It loads the `aws-sdk-kms` gem when it is built, never when the class loads, so that the names of the keys of
      # a message can be shown without the gem, see .identity.
      #
      # It tags each exception of a request to KMS with the kind of failure that it means, keeping its class:
      # `IOStreams::Errors::Unavailable` when KMS could not be reached, or could not handle the request at the time, once
      # the AWS SDK has retried it, so that the same request can succeed later, and `IOStreams::Errors::MissingKey` for
      # any other, such as a key that the credentials may not use, that is disabled or does not exist, or credentials that
      # are missing, since the key then cannot be used until the configuration changes. A wrapped data key that the key
      # does not decrypt, since it was changed, or its message's encryption context was, is not the keyring's to unwrap,
      # as for a raw AES keyring, see #unwrap.
      #
      # It is frozen, and its #inspect shows only the identifier of its key, never its client or the credentials within
      # it. It holds an AWS client, so like an S3 path, it works only in the main Ractor, and once it is registered, see
      # `IOStreams.register_keyring`, no other Ractor can read the registry of keyrings, also for its other keyrings.
      class AwsKms
        # The provider ID of the wrapped data keys of a KMS key, which the format reserves for them.
        PROVIDER_ID = "aws-kms"

        # The longest identifier of a key, in bytes, that KMS takes.
        MAX_KEY_ID_LENGTH = 2048

        # The most grant tokens that a request to KMS takes.
        MAX_GRANT_TOKENS = 10

        # The start of the identifier of a key that is the name of an alias, rather than the ID of a key.
        ALIAS_PREFIX = "alias/"

        # The error codes of KMS that mean the request could not be handled at the time, so that the same request can
        # succeed later, and the HTTP statuses that mean so for any other code, once the AWS SDK has retried it.
        UNAVAILABLE_CODES = %w[
          DependencyTimeoutException KeyUnavailableException KMSInternalException ThrottlingException
        ].freeze
        UNAVAILABLE_STATUSES = [429, 500, 502, 503, 504].freeze

        # The error codes of KMS `Decrypt` that mean the key does not decrypt the wrapped data key: it was encrypted with
        # another key, or was changed, or the encryption context of its message was.
        NOT_DECRYPTED_CODES = %w[IncorrectKeyException InvalidCiphertextException].freeze

        # Returns [String] the KMS key that the supplied wrapped data key names, its ARN, as text, or nil when it is not a
        # wrapped data key of a KMS key, see `IOStreams::Encrypted::Keyrings.identity`.
        def self.identity(wrapped_key)
          return unless wrapped_key.provider_id == PROVIDER_ID

          arn = Arn.key(wrapped_key.provider_info)
          "the AWS KMS key #{Keyrings.quote(arn)}" if arn
        end

        # The ARNs of KMS keys and aliases, as the specification describes them, see framework/aws-kms/aws-kms-key-arn.md:
        # six parts that are not empty, separated by colons, of which the first is "arn" and the third "kms", and the last
        # a resource type, "key" or "alias", and an ID, separated by a slash.
        module Arn
          # The resource types of a KMS ARN: a key, or an alias of one.
          RESOURCE_TYPES = %w[key alias].freeze

          # Returns [String] the resource type of the KMS ARN, "key" or "alias", or nil when the text is not a KMS ARN.
          def self.resource_type(text)
            return unless text&.start_with?("arn:")

            parts = text.split(":", 6)
            return unless parts.size == 6 && parts.none?(&:empty?) && parts[2] == "kms"

            type, id = parts[5].split("/", 2)
            type if RESOURCE_TYPES.include?(type) && id && !id.empty?
          end

          # Returns [String] the supplied String, such as the provider information of a wrapped data key, as UTF-8 text
          # when it is the ARN of a KMS key, or nil when it is not.
          def self.key(value)
            text = Encrypted.utf8(value)
            text if resource_type(text) == "key"
          end

          # Returns [String] the region that the KMS ARN names, or nil when the text is not a KMS ARN.
          def self.region(text)
            text.split(":", 6)[3] if resource_type(text)
          end
        end
        private_constant :Arn

        # Returns [String] the identifier of the key, as it was supplied.
        attr_reader :key_id

        # Loads the `aws-sdk-kms` gem, raising LoadError when it is not installed.
        #
        # Raises ArgumentError for a key identifier that is not the ARN of a key or of an alias, the ID of a key, or the
        # name of an alias, a client that is not an `Aws::KMS::Client`, or grant tokens that are not an Array of up to 10
        # Strings, and `Aws::Errors::MissingRegionError`, an ArgumentError, when no client is supplied for a key
        # identifier that is not an ARN, and the AWS SDK finds no region in its environment.
        #
        # Parameters
        #   key_id: [String]
        #     The KMS key that wraps each data key: its key ARN, such as
        #     "arn:aws:kms:us-east-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab". Data keys are wrapped with
        #     the key of an alias ARN, a key ID, or an alias name, such as "alias/acme-files", too, but a message records
        #     the ARN of the key, so only a keyring of the key ARN unwraps them.
        #
        #   client: [Aws::KMS::Client]
        #     The client that makes the requests to KMS, with its credentials, region and other options, such as the
        #     `stub_responses: true` of a test.
        #     Default: a new client of the region of an ARN, otherwise of the region that the AWS SDK finds in its
        #     environment, with the credentials that it finds there.
        #
        #   grant_tokens: [Array<String>]
        #     The grant tokens that each request supplies, of a grant that KMS may not have made effective yet.
        #     Default: none
        def initialize(key_id:, client: nil, grant_tokens: nil)
          Utils.load_soft_dependency("aws-sdk-kms", "AWS KMS keyrings")
          @key_id          = identifier(key_id)
          @client          = kms_client(client)
          @request_options = tokens(grant_tokens)
          freeze
        end

        # Returns [IOStreams::Encrypted::WrappedKey] the data key encrypted by KMS with the key, and the encryption
        # context of the message as its KMS encryption context, with the ARN of the key that KMS answers with.
        #
        # Raises the exception of the AWS SDK for a request that fails, tagged with the kind of failure that it means, see
        # the class, and `IOStreams::Errors::StreamFailure` tagged as `IOStreams::Errors::MissingKey` when KMS answers
        # with an identifier of the key that is not the ARN of a key, which no reader would find.
        #
        # Parameters
        #   data_key: [String]
        #     The data key of a message.
        #
        #   context: [IOStreams::Encrypted::Context]
        #     The encryption context of the message.
        def wrap(data_key, context)
          response = request(:encrypt, key_id: @key_id, plaintext: data_key, encryption_context: context.to_h)
          arn      = Arn.key(response.key_id.to_s)
          unless arn
            message = "AWS KMS answered the request to encrypt a data key with the key #{@key_id.inspect} with the key " \
                      "#{response.key_id.inspect}, which is not the ARN of a key"
            raise(Errors::MissingKey.tag(Errors::StreamFailure.new(message)))
          end

          WrappedKey.new(provider_id: PROVIDER_ID, provider_info: arn, ciphertext: response.ciphertext_blob)
        end

        # Returns [String] the data key of the first of the wrapped data keys that is this keyring's own, since it names
        # the key by the ARN that the keyring has, and that KMS decrypts with the key and the encryption context of the
        # message, or nil when none does. A wrapped data key that names the key, but that KMS does not decrypt, or answers
        # for with another key or a data key of another length, was changed, or belongs to a message whose encryption
        # context was changed, so the next one is tried. A keyring whose key identifier is not a key ARN has no wrapped
        # data keys of its own, and makes no request.
        #
        # Raises the exception of the AWS SDK for any other request that fails, tagged with the kind of failure that it
        # means, see the class, and `IOStreams::Errors::StreamFailure` tagged as `IOStreams::Errors::Corrupt` for a
        # wrapped data key of KMS whose provider information is not the ARN of a key, which no writer writes.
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

            data_key = decrypt(wrapped_key, context)
            return data_key if data_key
          end
          nil
        end

        def inspect
          "#<#{self.class.name} key_id=#{@key_id.inspect}>"
        end

        alias to_s inspect

        private

        # Returns [true|false] whether the wrapped data key names this keyring's key.
        #
        # Raises for a wrapped data key of KMS whose provider information is not the ARN of a key.
        def own?(wrapped_key)
          return false unless wrapped_key.provider_id == PROVIDER_ID

          arn = Arn.key(wrapped_key.provider_info)
          return arn == @key_id if arn

          info = wrapped_key.provider_info
          raise(Encrypted.corrupt("A data key of the encrypted data wrapped with AWS KMS names its key with provider " \
                                  "information that is not the ARN of a key: #{Keyrings.quote(Encrypted.utf8(info) || info)}"))
        end

        # Returns [String] the data key that KMS decrypts the wrapped data key to, with the key and the encryption
        # context, or nil when it does not decrypt it, or answers for another key or with a data key of another length.
        def decrypt(wrapped_key, context)
          response = request(
            :decrypt,
            key_id: @key_id, ciphertext_blob: wrapped_key.ciphertext, encryption_context: context.to_h
          )
          data_key = response.plaintext
          return unless response.key_id == @key_id && data_key&.bytesize == Suite::DATA_KEY_LENGTH

          data_key.b.freeze
        rescue ::Aws::KMS::Errors::ServiceError => e
          raise unless NOT_DECRYPTED_CODES.include?(e.code)

          nil
        end

        # Returns the response of the request to KMS, with the grant tokens, tagging an exception that it raises with the
        # kind of failure that it means, see #failure_kind.
        def request(operation, **params)
          @client.public_send(operation, **params, **@request_options)
        rescue StandardError => e
          kind = failure_kind(e)
          raise unless kind

          raise(kind.tag(e))
        end

        # Returns [Module] the kind of failure that an exception raised by a request to KMS means, or nil when the AWS SDK
        # did not raise it.
        def failure_kind(exception)
          case exception
          when ::Aws::Errors::ServiceError
            unavailable?(exception) ? Errors::Unavailable : Errors::MissingKey
          when ::Seahorse::Client::NetworkingError
            # KMS could not be reached, once the AWS SDK has retried the request, unless its host, such as that of a
            # custom endpoint, does not resolve, which a retry does not change.
            Errors::Unavailable.unknown_host?(exception.original_error) ? Errors::MissingKey : Errors::Unavailable
          when ::Aws::Errors::MissingCredentialsError, ::Aws::Sigv4::Errors::MissingCredentialsError,
               ::Aws::Errors::NoSuchEndpointError
            Errors::MissingKey
          end
        end

        # Returns [true|false] whether the error that KMS answered with means that it could not handle the request at the
        # time.
        def unavailable?(exception)
          UNAVAILABLE_CODES.include?(exception.code) ||
            UNAVAILABLE_STATUSES.include?(exception.context&.http_response&.status_code)
        end

        # Returns [String] the identifier of the key, as frozen text.
        def identifier(key_id)
          text = Encrypted.utf8(key_id) if key_id.is_a?(String)
          return text if text && valid_identifier?(text)

          raise(ArgumentError, "The key_id of an AWS KMS keyring must be the ARN of a KMS key, such as " \
                               "\"arn:aws:kms:us-east-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab\", the " \
                               "ARN of an alias, the ID of a key, or the name of an alias, not #{key_id.inspect}")
        end

        # Returns [true|false] whether the text is an identifier of a KMS key: the ARN of a key or of an alias, the name
        # of an alias, or the ID of a key, of printable ASCII without spaces. See framework/aws-kms/aws-kms-key-arn.md of
        # the specification.
        def valid_identifier?(text)
          return false unless text.bytesize <= MAX_KEY_ID_LENGTH && text.match?(/\A[\x21-\x7E]+\z/)
          return !Arn.resource_type(text).nil? if text.start_with?("arn:")
          return text.length > ALIAS_PREFIX.length if text.start_with?(ALIAS_PREFIX)

          true
        end

        # Returns [Aws::KMS::Client] the supplied client, or a new one of the region of the key ARN.
        def kms_client(client)
          if client.nil?
            region = Arn.region(@key_id)
            return region ? ::Aws::KMS::Client.new(region: region) : ::Aws::KMS::Client.new
          end
          return client if client.is_a?(::Aws::KMS::Client)

          raise(ArgumentError, "The client of an AWS KMS keyring must be an Aws::KMS::Client, not a #{client.class}")
        end

        # Returns [Hash] the grant tokens as the options of each request, frozen, or none.
        def tokens(grant_tokens)
          return {}.freeze if grant_tokens.nil?

          valid = grant_tokens.is_a?(Array) && grant_tokens.size <= MAX_GRANT_TOKENS &&
                  grant_tokens.all? { |token| token.is_a?(String) && !token.empty? }
          unless valid
            raise(ArgumentError, "The grant_tokens of an AWS KMS keyring must be an Array of up to #{MAX_GRANT_TOKENS} " \
                                 "Strings that are not empty")
          end

          grant_tokens.empty? ? {}.freeze : {grant_tokens: grant_tokens.map { |token| token.dup.freeze }.freeze}.freeze
        end
      end
    end
  end
end
