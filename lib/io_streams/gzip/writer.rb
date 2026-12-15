# frozen_string_literal: true

require "zlib"

module IOStreams
  module Gzip
    class Writer < IOStreams::Writer
      # The compression levels of zlib: -1 for its default, and from 0, no compression, to 9, the best compression.
      LEVELS = (::Zlib::DEFAULT_COMPRESSION..::Zlib::BEST_COMPRESSION)

      def self.option_names
        %i[level]
      end

      # Raises ArgumentError for a level that zlib cannot compress with, such as 10, so that it raises before a path opens
      # its output, which would replace an existing file, see `IOStreams::StreamFormat#check_stream`.
      def self.check(level: nil)
        return if level.nil? || (level.is_a?(Integer) && LEVELS.cover?(level))

        raise(ArgumentError, "Invalid gzip level #{level.inspect}: supply an Integer from 0, no compression, to 9, the " \
                             "best compression, or -1 for the default")
      end

      # Write to a stream, compressing with GZip
      #
      # Parameters
      #   level: [Integer]
      #     Compression level, from 0 (no compression) to 9 (best compression).
      #     Default: Zlib::DEFAULT_COMPRESSION
      #
      # The stream supplied to the block is the `Zlib::GzipWriter`, with the methods of an IO that write, see
      # `IOStreams::Writable`, since on JRuby its `#write` takes only one argument, and a `#flush`, `#close` and `#finish`
      # of its own, see Stream.
      #
      # The output stream is not closed, since it belongs to the caller, also when the block closes the stream.
      #
      # The gzip trailer is written when the block returns, including when it leaves early, such as with `break`, so
      # that what was written is a complete gzip file. It is not written when the block raises, or its thread is killed,
      # so that the output does not look like a complete file of the partial data, see `IOStreams::AbortableOutput`,
      # unless the block closed the stream first, which writes it at once, see `Stream#close`.
      def self.stream(output_stream, level: nil)
        check(level: level)

        output = Output.new(output_stream)
        io     = ::Zlib::GzipWriter.new(output, level)
        stream = Stream.new(io, output)
        # Unlike #close, #finish does not close the output stream. Unless the block closed the stream, which wrote the
        # gzip trailer, see `Stream#close`.
        finish = -> { io.finish unless stream.closed? }
        abort  = lambda do
          output.discard
          finish.call
        end
        Utils.finish_or_abort(finish: finish, abort: abort) { yield(stream) }
      end

      # The stream that the writer yields: the `Zlib::GzipWriter`, with the methods of an IO that write, see
      # `IOStreams::Writable::Adapter`, whose `#flush` can be called at any time, as `IO#flush` can, so that code that
      # flushes on a timer, or after each batch, writes a gzip file that reads back, and the data flushed reaches the
      # output stream, as it does on every platform, see #flush.
      #
      # `#close` leaves the output stream open, since it belongs to the caller, see #close. `#finish` and the deprecated
      # `#to_io` return the output stream, as the gem's writer does, which the application must not write to, since what
      # it writes there is not compressed, which corrupts the file, see #finish and #to_io.
      class Stream < Writable::Adapter
        # Parameters
        #   gzip_writer: [Zlib::GzipWriter]
        #     The writer that compresses.
        #
        #   output: [IOStreams::Gzip::Writer::Output]
        #     The output stream that the gzip writer writes to, which flushes the stream below it only when that has
        #     `#flush`.
        def initialize(gzip_writer, output)
          super(gzip_writer)
          @output = output
          @closed = false
        end

        # Like `IO#close`: ends the gzip data, writing its trailer, and flushes the output stream, as `IO#close` flushes
        # what it holds, after which nothing more can be written. Returns nil, as `IO#close` does, and does nothing once
        # the stream is closed. The writer ends the gzip data itself once the block returns, so the block need not close
        # the stream.
        #
        # Unlike `Zlib::GzipWriter#close`, leaves the output stream open, since it belongs to the caller, as the stream of
        # the `.bz2` writer does, and returns nil, rather than the output stream, which it closed.
        #
        # Since it writes the trailer at once, the output holds a complete gzip file of what was written before it, even
        # when the block then raises.
        def close
          return if closed?

          __getobj__.finish
          @closed = true
          @output.flush
          nil
        end

        # Like `Zlib::GzipWriter#finish`: ends the gzip data, as #close does, and returns the output stream, as the gem
        # does, so that code that asks it what an IO answers, such as `#fileno` or `#fsync` of the file of a path, keeps
        # working. Can be called again, as #close can, returning the output stream each time.
        #
        # Do not write to the output stream it returns: what is written there follows the end of the gzip data without
        # being compressed, which corrupts the file.
        def finish
          close
          @output
        end

        # Returns [true|false] whether the stream is closed, see #close, also on JRuby, whose `Zlib::GzipWriter#finish`
        # leaves the gem's writer open, though it writes no more.
        def closed?
          @closed || __getobj__.closed?
        end

        # Like `Zlib::GzipWriter#flush`: writes what was written so far to the output stream, compressed, flushing it
        # with the flush of zlib supplied, `Zlib::SYNC_FLUSH` by default, and flushes the output stream. Returns self, as
        # `IO#flush` returns the IO, rather than what the `#flush` of the gem returns, the gem's writer, or nil on JRuby.
        #
        # Where the gem cannot flush at any time, or does not flush the output stream:
        #
        # * On MRI, before anything is written, the gem writes what it flushes ahead of the gzip header, which it writes
        #   with the first write, so that the file cannot be read. So an empty write writes the header first, which
        #   writes nothing else, apart from a flush in sync mode, see below. On JRuby it writes nothing.
        #
        # * On MRI, the gem raises `Zlib::BufError` when nothing was written since a flush that went as far, since zlib's
        #   deflate returns `Z_BUF_ERROR` when it cannot make progress, which, for a flush, which supplies deflate no
        #   input, and room in its output buffer, which the gem makes, is only when it has nothing to flush: such as two
        #   flushes in a row, a `Zlib::SYNC_FLUSH` after a `Zlib::FULL_FLUSH`, or a flush after a write in sync mode,
        #   `#sync=`, which flushes after each write, as the empty write does. It raises before it writes to the output
        #   stream, or flushes it, so the rest of the flush is asked of the gem without deflate, with `Zlib::NO_FLUSH`,
        #   which writes what deflate gave it, nothing, and flushes the output stream. A `Zlib::BufError` that the
        #   output stream raises, such as a gzip writer of a gem below it with nothing to flush, is raised, see
        #   `Output#raised?`.
        #
        # * On JRuby, the gem writes what it flushes to the output stream, but does not flush it, so that it can stay in
        #   the buffer of a File, so the output stream is flushed here.
        def flush(flush = ::Zlib::SYNC_FLUSH)
          gzip_writer = __getobj__
          begin
            gzip_writer.write("") if gzip_writer.pos.zero?
            gzip_writer.flush(flush)
          rescue ::Zlib::BufError => e
            raise if @output.raised?(e)

            gzip_writer.flush(::Zlib::NO_FLUSH)
          end
          @output.flush if defined?(::JRuby)
          self
        end

        # Deprecated. Like `Zlib::GzipWriter#to_io`: returns the output stream, which the application must not write to,
        # since what is written there is not compressed, which corrupts the file. `#to_io` converts an object to the IO
        # that it is, such as for `IO.select`, which neither this stream nor the output stream is.
        def to_io
          Deprecation.warn(
            "#to_io of a stream that compresses with gzip is deprecated, since it returns the stream below the compression, " \
            "where what is written is not compressed, which corrupts the file. Write to the stream itself instead. " \
            "IOStreams v4.0 will remove it"
          )
          __getobj__.to_io
        end
      end

      # The output stream that the writer gives `Zlib::GzipWriter`, which also tells whether an exception was raised by
      # the stream below it, from a write or flush, rather than by the gem, see #raised?.
      class Output < AbortableOutput
        def initialize(output_stream)
          super
          @raised = nil
        end

        def flush
          super
        rescue ::StandardError => e
          @raised = e
          raise
        end

        # Returns [true|false] whether the exception is the last one that the stream below raised, to a write or flush,
        # so that `Stream#flush` tells a `Zlib::BufError` that the stream below raised, such as a gzip writer of a gem,
        # from the one that the gem raises when it has nothing to flush.
        def raised?(exception)
          exception.equal?(@raised)
        end

        private

        def write_data(data)
          super
        rescue ::StandardError => e
          @raised = e
          raise
        end
      end
    end
  end
end
