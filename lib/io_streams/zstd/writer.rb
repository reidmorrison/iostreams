# frozen_string_literal: true

module IOStreams
  module Zstd
    class Writer < IOStreams::Writer
      # The compression levels of zstd: from 1, the fastest, to 22, the best compression, 0 for its default, 3, and
      # negative levels, down to -131072, for even faster compression.
      LEVELS = (-131_072..22)

      def self.option_names
        %i[level]
      end

      # Raises ArgumentError for a level that zstd cannot compress with, such as 23, which zstd would silently lower, or
      # "19", and LoadError when the zstd library is not installed, see `IOStreams::Zstd.library`, so that they raise
      # before a path opens its output, which would replace an existing file, see `IOStreams::StreamFormat#check_stream`.
      def self.check(level: nil)
        Zstd.library.load_dependency
        return if level.nil? || (level.is_a?(Integer) && LEVELS.cover?(level))

        raise(ArgumentError, "Invalid zstd level #{level.inspect}: supply an Integer from 1, the fastest, to 22, the best " \
                             "compression, 0 for the default, or a negative level, down to -131072, for faster compression")
      end

      # Write to a stream, compressing with Zstandard.
      #
      # Parameters
      #   level: [Integer]
      #     Compression level, from 1 (fastest) to 22 (best compression),
      #     or a negative level for even faster compression.
      #     Default: 3
      #
      # The stream supplied to the block responds to the methods of an IO that write, see `IOStreams::Writable`, and to
      # `#flush` and `#close`, see Compressor.
      #
      # The output stream is not closed, since it belongs to the caller, also when the block closes the stream.
      #
      # The end of the zstd frame is written when the block returns, including when it leaves early, such as with
      # `break`. It is not written when the block raises, or its thread is killed, so that the output does not look like
      # a complete file of the partial data, unless the block closed the stream first, which writes it at once, see
      # `Compressor#close`.
      def self.stream(output_stream, level: nil)
        check(level: level)

        encoder    = Zstd.library.encoder(output_stream, level: level)
        compressor = Compressor.new(encoder)
        Utils.finish_or_abort(finish: -> { compressor.__send__(:finish) }, abort: -> { encoder.close }) do
          yield compressor
        end
      end

      # Writes data to an encoder of the zstd library, as an IO, see `IOStreams::Writable`, which `#flush` and `#close`
      # as an IO does.
      class Compressor
        include Writable

        def initialize(encoder)
          @encoder = encoder
          @closed  = false
          @failed  = false
        end

        # Like `IO#flush`: writes what was written so far to the output stream, compressed, ending the block of zstd in
        # progress, which a reader then decompresses, and flushes the output stream, when it has `#flush`, as a File
        # does, while the stream of a format that an application registers may not. Can be called at any time, including
        # before anything is written, and again with nothing new to flush, which writes nothing. Returns self, as
        # `IO#flush` returns the IO.
        #
        # Each flush ends a block of zstd, so flushing often, such as after each line, compresses less well.
        #
        # Raises IOError once the stream is closed, as `IO#flush` does.
        def flush
          check_open
          @encoder.flush
          self
        end

        # Like `IO#close`: ends the zstd frame at once, so that the output holds a complete file of what was written,
        # even when the block then raises, and flushes the output stream, as `IO#close` flushes what it holds, after
        # which nothing more can be written. Returns nil, as `IO#close` does, and does nothing once the stream is closed.
        # The writer ends the frame itself once the block returns, so the block need not close the stream.
        #
        # The stream is closed even when ending the frame raises, such as when the output stream fails, as an IO is
        # closed when its `#close` raises, and the writer then raises once the block returns, see #finish.
        #
        # Leaves the output stream open, since it belongs to the caller.
        def close
          return if closed?

          @closed = true
          begin
            @encoder.finish
          rescue Exception # rubocop:disable Lint/RescueException -- whatever stops the end of the frame
            @failed = true
            raise
          end
          @encoder.flush
          nil
        end

        # Returns [true|false] whether the stream is closed, see #close, or the block of the writer has returned.
        def closed?
          @closed
        end

        # Like `IO#write`, see `IOStreams::Writable#write`. Raises IOError once the stream is closed, even for no objects,
        # as `IO#write` does.
        def write(*objects)
          check_open
          super
        end

        private

        # Ends the zstd frame once the block returns, unless #close ended it, and closes the stream, so that a write once
        # the block has returned raises, as it does once the block closed it, rather than starting another frame. Raises
        # IOError when #close failed to end it, even when the block rescued that failure, so that what was written is not
        # kept as a complete file, see `IOStreams::Utils.finish_or_abort`.
        def finish
          raise(IOError, "The zstd frame is not complete, since ending it with #close failed") if @failed
          return if closed?

          @closed = true
          @encoder.finish
        end

        # Raises IOError once the stream is closed, as an IO does.
        def check_open
          raise(IOError, "closed stream") if closed?
        end

        # Returns [Integer] the number of bytes written, before compression.
        def write_data(data)
          @encoder.write(data) unless data.empty?
          data.bytesize
        end
      end
    end
  end
end
