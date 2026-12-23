# frozen_string_literal: true

require "securerandom"

module IOStreams
  module Encrypted
    class Writer < IOStreams::Writer
      # The number of bytes of plaintext in each frame but the final one, by default: 64 KiB, at which AES-GCM runs at
      # close to its full speed, where the SDKs' default, 4 KiB, costs a third to three quarters of it.
      DEFAULT_FRAME_LENGTH = 65_536

      # The start of the keys of an encryption context that the format reserves for the SDKs, such as
      # "aws-crypto-public-key", which holds the public key of a signed message.
      RESERVED_PREFIX = "aws-crypto-"

      def self.option_names
        %i[keyring context frame_length]
      end

      # Raises what .stream would raise before it writes anything: ArgumentError when the keyring option names no keyring
      # that is registered, such as `:default` before one is registered, or is not a name, an Array of names or a
      # keyring, when it names more keyrings than a reader reads, when the encryption context is not a Hash of Strings,
      # or has a key that the format reserves, or for a frame length that is not an Integer from 1 to 16 MiB, so that
      # they raise before a path opens its output, which would replace an existing file, see
      # `IOStreams::StreamFormat#check_stream`. See .stream for the options.
      def self.check(keyring: nil, context: nil, frame_length: nil)
        settings(keyring, context, frame_length)
        nil
      end

      # Writes the data encrypted, in version 2 of the message format of the AWS Encryption SDK, with the algorithm
      # suite 0x0478, AES_256_GCM_HKDF_SHA512_COMMIT_KEY, which the SDKs and the AWS Encryption CLI read.
      #
      # Each message has a new random data key, which each keyring wraps, and a new random message ID, from which the
      # suite derives the key of its frames, and a commitment to its data key, which its header holds. The plaintext
      # is sealed one frame at a time, as it is written, so that only one frame is held at a time.
      #
      # The stream supplied to the block responds to the methods of an IO that write, see `IOStreams::Writable`, to
      # `#flush`, which does not write the frame in progress, see `IOStreams::Encrypted::Writer::Frames#flush`, and to
      # `#close`, which writes the final frame at once, see `IOStreams::Encrypted::Writer::Frames#close`.
      #
      # The output stream is not closed, since it belongs to the caller, also when the block closes the stream.
      #
      # The final frame is written when the block returns, including when it leaves early, such as with `break`. It is
      # not written when the block raises, or its thread is killed, so that the output is not a complete message of the
      # partial data, and every reader raises for it, unless the block closed the stream first.
      #
      # Parameters
      #   keyring: [Symbol|String|Array<Symbol|String>|#wrap and #unwrap]
      #     The keyring that wraps the data key: the name of a keyring registered with `IOStreams.register_keyring`, an
      #     Array of names, of up to 16 keyrings, each of which wraps the data key, so that each one alone reads the
      #     message, or a keyring itself, see `IOStreams::Encrypted::Keyrings`.
      #     Default: the keyring registered as `:default`
      #
      #   context: [Hash<String, String>]
      #     The encryption context: pairs of text, which are not secret, that the message holds and authenticates, and
      #     which each keyring wraps the data key with, such as `{"tenant" => "42"}`. Its keys cannot start with
      #     "aws-crypto-", which the format reserves.
      #     Default: {}
      #
      #   frame_length: [Integer]
      #     The number of bytes of plaintext in each frame, from 1 to 16 MiB, which the readers of every SDK read.
      #     Default: 65,536
      def self.stream(output_stream, keyring: nil, context: nil, frame_length: nil, &)
        keyrings, context, frame_length = settings(keyring, context, frame_length)
        data_key   = SecureRandom.random_bytes(Suite::DATA_KEY_LENGTH).freeze
        message_id = SecureRandom.random_bytes(Header::MESSAGE_ID_LENGTH)
        suite      = Suite::COMMIT_KEY
        keys       = suite.derive(data_key, message_id)
        header     = Header.new(
          suite: suite, message_id: message_id, context: context, wrapped_keys: wrap(keyrings, data_key, context),
          frame_length: frame_length, commitment: keys.commitment
        )
        output_stream.write(header.seal(keys.frame_key))

        Frames.write(output_stream, Body.new(keys.frame_key, message_id, frame_length), &)
      end

      # Returns [Array(Array, IOStreams::Encrypted::Context, Integer)] the keyrings, the encryption context and the frame
      # length of the supplied options, once each is checked, see .check.
      def self.settings(keyring, context, frame_length)
        keyrings = Keyrings.for_writing(keyring)
        if keyrings.size > Encrypted::MAX_WRAPPED_KEYS
          raise(ArgumentError, "The keyring option names #{keyrings.size} keyrings, more than the " \
                               "#{Encrypted::MAX_WRAPPED_KEYS} whose wrapped data keys a reader reads")
        end

        [keyrings, encryption_context(context), length(frame_length)]
      end
      private_class_method :settings

      # Returns [IOStreams::Encrypted::Context] the context of the supplied pairs.
      def self.encryption_context(pairs)
        context  = Context.new(pairs.nil? ? {} : pairs)
        reserved = context.to_h.keys.select { |key| key.start_with?(RESERVED_PREFIX) }
        return context if reserved.empty?

        raise(ArgumentError, "The encryption context cannot hold the key #{reserved.first.inspect}, since keys that start " \
                             "with #{RESERVED_PREFIX.inspect} are reserved for the AWS Encryption SDK")
      end
      private_class_method :encryption_context

      # Returns [Integer] the frame length.
      def self.length(frame_length)
        return DEFAULT_FRAME_LENGTH if frame_length.nil?
        return frame_length if frame_length.is_a?(Integer) && frame_length.between?(1, Encrypted::MAX_FRAME_LENGTH)

        raise(ArgumentError, "Invalid frame_length #{frame_length.inspect}: supply an Integer from 1 to " \
                             "#{Encrypted::MAX_FRAME_LENGTH}, 16 MiB, the bytes of plaintext in each frame")
      end
      private_class_method :length

      # Returns [Array<IOStreams::Encrypted::WrappedKey>] the data key, wrapped by each keyring.
      def self.wrap(keyrings, data_key, context)
        keyrings.map do |keyring|
          wrapped_key = keyring.wrap(data_key, context)
          next wrapped_key if wrapped_key.is_a?(WrappedKey)

          raise(ArgumentError, "The keyring #{keyring.class} returned a #{wrapped_key.class} from #wrap, rather than an " \
                               "IOStreams::Encrypted::WrappedKey")
        end
      end
      private_class_method :wrap

      # Seals the plaintext that is written to it into the frames of a message, see `IOStreams::Encrypted::Body`, as an
      # IO, see `IOStreams::Writable`, holding no more than one frame of it: a frame is written once the plaintext that
      # follows it is written, so that the final frame holds the end of the plaintext, and is empty only for a message of
      # no plaintext.
      class Frames
        include Writable

        # Yields the frames of the body, written to the output stream, as an IO, and writes the final frame, which holds
        # the rest of the plaintext, once the block returns, including when it leaves early, such as with `break`, unless
        # the block closed the frames first, which wrote it, see #close. The final frame is not written when the block
        # raises, or its thread is killed, see `IOStreams::Utils.finish_or_abort`. Returns the result of the block.
        #
        # Only this method and #close write the final frame, since the final frame ends the message: a final frame
        # written before the end of the plaintext would leave the frames that follow it outside the message, which no
        # reader then reads. So once the final frame is written, and once the block ends, however it ends, the frames
        # take no more plaintext, see #check_open.
        def self.write(output_stream, body)
          frames = new(output_stream, body)
          Utils.finish_or_abort(finish: -> { frames.__send__(:complete) }, abort: -> { frames.__send__(:abandon) }) do
            yield frames
          end
        end

        private_class_method :new

        def initialize(output_stream, body)
          @output_stream = output_stream
          @body          = body
          @frame_length  = body.frame_length
          @buffer        = String.new(encoding: Encoding::BINARY)
          @closed        = false
          @failed        = false
        end

        # Like `IO#write`, see `IOStreams::Writable#write`. Raises IOError once the frames are closed, or the block of .write
        # has ended, even for no objects, as `IO#write` does once the IO is closed.
        def write(*objects)
          check_open
          super
        end

        # Returns self, as `IO#flush` returns the IO, once the output stream is flushed, when it has `#flush`, as a File
        # does, while the stream of a format that an application registers may not. Takes no arguments, as `IO#flush`.
        #
        # It does not write the frame in progress, so the plaintext written since the last frame that was written, up to
        # the frame length, is not in the output after a flush: it is written once more plaintext follows it, or as the
        # final frame when the block returns. Every frame but the final one holds exactly the frame length of plaintext,
        # since a frame records no length of its own, and only the final frame, which ends the message, may hold less,
        # see `IOStreams::Encrypted::Body`.
        #
        # Raises IOError once the frames are closed, or the block of .write has ended, as `IO#flush` does once the IO is
        # closed.
        def flush
          check_open
          flush_output
          self
        end

        # Like `IO#close`: writes the final frame, which holds the rest of the plaintext, at once, so that the output
        # holds a complete message of what was written, even when the block then raises, and flushes the output stream,
        # when it has `#flush`, as `IO#close` flushes what it holds, after which nothing more can be written, see
        # #check_open. Returns nil, as `IO#close` does, and does nothing once the frames are closed. .write writes the
        # final frame itself once the block returns, so the block need not close the frames.
        #
        # The frames are closed even when writing the final frame raises, such as when the output stream fails, as an IO
        # is closed when its `#close` raises, and .write then raises once the block returns, see #complete.
        #
        # Leaves the output stream open, since it belongs to the caller.
        def close
          return if closed?

          @closed = true
          begin
            finish
          rescue Exception # rubocop:disable Lint/RescueException -- whatever stops the final frame
            @failed = true
            raise
          end
          flush_output
          nil
        end

        # Returns [true|false] whether the frames take no more plaintext: once the final frame is written, see #close, or
        # the block of .write has ended.
        def closed?
          @buffer.nil?
        end

        private

        # Writes the final frame once the block of .write returns, unless #close wrote it. Raises IOError when #close
        # failed to write it, even when the block rescued that failure, so that the output is not kept as a complete
        # message, see `IOStreams::Utils.finish_or_abort`.
        def complete
          raise(IOError, "The .encrypted message is not complete, since writing its final frame with #close failed") if @failed

          finish unless closed?
        end

        # Writes the final frame, which holds the rest of the plaintext, after which no more can be written, see .write.
        def finish
          plaintext = @buffer
          @buffer   = nil
          @output_stream.write(@body.seal_final(plaintext))
        end

        # Takes no more plaintext, without writing the final frame, so that the message is not complete, see .write.
        def abandon
          @buffer = nil
        end

        # Raises IOError once the frames are closed, or the block of .write has ended, which leaves no buffer, see #finish
        # and #abandon, as an IO raises once it is closed, since plaintext written then would be lost, or be written after
        # the end of the message, or to an output that was discarded.
        def check_open
          return unless closed?
          raise(IOError, "closed stream") if @closed

          raise(IOError, "The stream of the .encrypted writer is finished, since its block has ended: write to it only " \
                         "within the block")
        end

        def flush_output
          @output_stream.flush if @output_stream.respond_to?(:flush)
        end

        # Returns [Integer] the number of bytes of plaintext written.
        #
        # Seals each frame from the data itself, without copying more of it than one frame at a time, so that a large
        # write, such as of a whole file as one String, does not hold a copy of it.
        def write_data(data)
          size   = data.bytesize
          offset = 0
          unless @buffer.empty?
            offset = [@frame_length - @buffer.bytesize, size].min
            @buffer << data.byteslice(0, offset).b
            return size if offset == size

            seal(@buffer)
            @buffer = String.new(encoding: Encoding::BINARY)
          end
          while size - offset > @frame_length
            seal(data.byteslice(offset, @frame_length).b)
            offset += @frame_length
          end
          @buffer << data.byteslice(offset..).b
          size
        end

        # Writes the frame of the plaintext.
        def seal(plaintext)
          @output_stream.write(@body.seal(plaintext))
        end
      end
    end
  end
end
