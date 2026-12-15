# frozen_string_literal: true

require "openssl"

module IOStreams
  module Encrypted
    class Reader < IOStreams::Reader
      # The AWS Encryption CLI's option that writes the algorithm suite that IOStreams reads, for the message that a
      # signed message raises with.
      UNSIGNED_CLI_OPTION = "--algorithm #{Suite::COMMIT_KEY.name}".freeze

      def self.option_names
        %i[keyring context]
      end

      # Returns [Module] `IOStreams::Errors::Corrupt` for an exception that OpenSSL raises for data that it cannot
      # decrypt, see `IOStreams::Reader.failure_kind`. `IOStreams::Encrypted::Cipher` already raises its own failure for
      # a tag that does not verify, on every Ruby, so this tags only what OpenSSL could raise otherwise.
      def self.failure_kind(exception)
        Errors::Corrupt if exception.is_a?(::OpenSSL::Cipher::CipherError)
      end

      # Reads data that the writer encrypted, see `IOStreams::Encrypted::Writer`, or that an AWS Encryption SDK or the
      # AWS Encryption CLI encrypted with the algorithm suite 0x0478, AES_256_GCM_HKDF_SHA512_COMMIT_KEY, decrypting it as
      # it is read.
      #
      # It reads the header, checks that its encryption context holds the pairs that `context` requires, asks the
      # keyrings to unwrap one of its data keys, checks the commitment to the data key and the tag of the header, which
      # authenticates the context, then hands on the plaintext of each frame once its tag verifies, so that only one frame is
      # held at a time, and no plaintext that was changed is ever handed on. The plaintext of the final frame is handed
      # on once no data follows it.
      #
      # The stream supplied to the block responds to #read, #readpartial and #eof?, see `IOStreams::ChunkReader`.
      #
      # Parameters
      #   keyring: [Symbol|String|Array<Symbol|String>|#wrap and #unwrap]
      #     The keyrings that are asked, in turn, to unwrap a data key of the message, each of which unwraps only a data
      #     key that it wrapped itself, by what identifies its key: the name of a keyring registered with
      #     `IOStreams.register_keyring`, an Array of names, or a keyring itself, which answers #wrap and #unwrap, see
      #     `IOStreams::Encrypted::Keyrings`.
      #     Default: every registered keyring
      #
      #   context: [Hash<String, String>]
      #     Pairs of text that the encryption context of the message must hold, such as `{"tenant" => "42"}`, so that a
      #     message written for another purpose under the same key is not read for this one.
      #     Default: {}, none
      #
      # Raises ArgumentError for a keyring option that names no registered keyring, or when no keyring is registered,
      # and for a context that is not a Hash of Strings, before it reads anything.
      #
      # Raises `IOStreams::Errors::StreamFailure` tagged as `IOStreams::Errors::MissingKey` when no keyring unwraps a
      # data key of the message, naming the keys that the message names, and tagged as `IOStreams::Errors::Corrupt` for
      # data that was changed, damaged, cut short, or followed by more data, that is not encrypted data, or that
      # IOStreams does not read: version 1 of the format, a signed message, of the algorithm suite 0x0578, content that is
      # not framed, frames longer than 16 MiB, more than 16 wrapped data keys, or an encryption context that lacks a pair
      # that `context` requires. When a keyring raised a failure tagged with its kind, such as
      # `IOStreams::Errors::Unavailable`, and no keyring unwraps a data key, raises that failure instead of
      # `IOStreams::Errors::MissingKey`, see .unwrap.
      def self.stream(input_stream, keyring: nil, context: nil)
        keyrings = Keyrings.for_reading(keyring)
        required = Context.new(context.nil? ? {} : context)
        header   = tag_failure { Header.read(input_stream, max_wrapped_keys: Encrypted::MAX_WRAPPED_KEYS) }
        check_suite(header.suite)
        check_frame_length(header.frame_length)
        check_context(header.context, required)

        data_key  = unwrap(header, keyrings)
        frame_key = tag_failure { header.frame_key(data_key) }

        io = Plaintext.new(input_stream, Body.new(frame_key, header.message_id, header.frame_length))
        yield io
      ensure
        io&.close
      end

      # Raises for a suite that signs each message, whose signature IOStreams does not verify.
      def self.check_suite(suite)
        return unless suite.signed?

        raise(Encrypted.corrupt("The encrypted data is signed, with the algorithm suite #{suite}, which IOStreams does " \
                                "not read: have its writer use the unsigned suite #{Suite::COMMIT_KEY}, such as with " \
                                "`#{UNSIGNED_CLI_OPTION}` in the AWS Encryption CLI"))
      end
      private_class_method :check_suite

      # Raises for a frame length longer than IOStreams reads, which the writer of the message chose.
      def self.check_frame_length(frame_length)
        return if frame_length <= Encrypted::MAX_FRAME_LENGTH

        raise(Encrypted.corrupt("The frame length in the header of the encrypted data is #{frame_length} bytes, more " \
                                "than the #{Encrypted::MAX_FRAME_LENGTH}, 16 MiB, that IOStreams reads"))
      end
      private_class_method :check_frame_length

      # Returns [String] the data key that the first keyring to unwrap one of the wrapped data keys returns.
      #
      # A keyring that raises a failure tagged with the kind of failure, such as `IOStreams::Errors::Unavailable` for a
      # key service that cannot be reached, does not stop the others, since another keyring may unwrap a data key of
      # its own. When none of them unwraps one, the first such failure is raised, so that a caller can rescue it by why
      # no data key was unwrapped, or the first `IOStreams::Errors::Unavailable` when any keyring raised one, since
      # reading again later can succeed, which a caller that retries a read that is `Unavailable` relies on. Any other
      # exception is raised at once.
      #
      # Raises `IOStreams::Errors::MissingKey` when none of the keyrings unwraps one, nor raises, naming the key that
      # each wrapped data key names, see `IOStreams::Encrypted::Keyrings.identity`.
      def self.unwrap(header, keyrings)
        failure = nil
        keyrings.each do |keyring|
          data_key = keyring.unwrap(header.wrapped_keys, header.context)
          return data_key unless data_key.nil?
        rescue Errors::StreamError, Errors::StorageError => e
          failure = e if failure.nil? || (e.is_a?(Errors::Unavailable) && !failure.is_a?(Errors::Unavailable))
        end
        raise(failure) if failure

        identities = header.wrapped_keys.map { |wrapped_key| Keyrings.identity(wrapped_key) }
        message    = "No keyring unwraps a data key of the encrypted data, which #{identities.size == 1 ? 'is' : 'are'} " \
                     "wrapped with #{identities.join(', and ')}: register a keyring of " \
                     "#{identities.size == 1 ? 'that key' : 'one of those keys'}, see IOStreams.register_keyring. A " \
                     "keyring of the same name with other key material, or a wrapped data key that was changed, does " \
                     "not unwrap it either"
        raise(Errors::MissingKey.tag(Errors::StreamFailure.new(message)))
      end
      private_class_method :unwrap

      # Raises unless the encryption context of the message holds every required pair.
      #
      # It is checked before any keyring is asked to unwrap a data key, so that a message written for another purpose
      # costs no request of a key service, such as a KMS key whose policy allows only the required pair, which would
      # refuse it as access denied rather than say which pair differs. A context that was changed to hold the required
      # pairs is still never read: a keyring that binds the context to the wrapped data key, as a raw AES keyring does,
      # does not unwrap it, which raises `MissingKey`, and otherwise the tag of the header does not verify, which raises
      # `Corrupt`. The value that the message holds is cut short, since it is not yet authenticated.
      def self.check_context(context, required)
        pairs = context.to_h
        required.to_h.each_pair do |key, value|
          next if pairs[key] == value

          found = pairs.key?(key) ? "holds #{key.inspect} => #{Encrypted.quote(pairs[key])}" : "lacks the key #{key.inspect}"
          raise(Encrypted.corrupt("The encryption context of the encrypted data #{found}, where reading requires " \
                                  "#{key.inspect} => #{value.inspect}"))
        end
      end
      private_class_method :check_context

      # Reads the plaintext of the frames of a message, see `IOStreams::Encrypted::Body`, as an IO, see
      # `IOStreams::ChunkReader`, holding one frame of it.
      class Plaintext
        include ChunkReader

        def initialize(input_stream, body)
          @input_stream = input_stream
          @body         = body
          @finished     = false
          @closed       = false
        end

        # Stops reading, without closing the input stream, which belongs to the caller.
        def close
          @closed = true
        end

        def closed?
          @closed
        end

        private

        # Returns [String] the plaintext of the next frame, or nil after the final frame, see `IOStreams::ChunkReader`.
        #
        # Raises `IOStreams::Errors::Corrupt` for data that follows the final frame, before its plaintext is handed on.
        def next_chunk
          return if @finished

          plaintext, final = Reader.tag_failure { @body.open(@input_stream) }
          return plaintext unless final

          more = @input_stream.read(1)
          raise(Encrypted.corrupt("The encrypted data holds more data after its final frame")) unless more.nil? || more.empty?

          @finished = true
          plaintext
        end
      end
    end
  end
end
