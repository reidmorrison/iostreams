# frozen_string_literal: true

module IOStreams
  module Zip
    class Writer < IOStreams::Writer
      def self.option_names
        %i[entry_file_name]
      end

      # Raises ArgumentError for an entry name that is not a String with a name, or that cannot be written in UTF-8,
      # see `IOStreams::Zip.utf8_entry_name`, and LoadError when the `zip_kit` gem is not installed, so that they raise
      # before a path opens its output, which would replace an existing file, see `IOStreams::StreamFormat#check_stream`.
      def self.check(entry_file_name: nil)
        written_entry_name(entry_file_name)
        nil
      end

      # Returns [String] the name in UTF-8 of the file to write within the zip file, "file" when none is supplied, and
      # raises as .check does.
      def self.written_entry_name(entry_file_name)
        Utils.load_soft_dependency("zip_kit", "Zip") unless defined?(ZipKit::Streamer)
        return "file" if entry_file_name.nil?

        unless entry_file_name.is_a?(String) && !entry_file_name.empty?
          raise(ArgumentError, "Invalid entry_file_name #{entry_file_name.inspect}: supply the name of the file within " \
                               "the zip file")
        end
        name = IOStreams::Zip.utf8_entry_name(entry_file_name)
        return name if name

        problem = IOStreams::Zip.entry_name_problem(entry_file_name)
        raise(ArgumentError, "Invalid entry_file_name #{entry_file_name.inspect}: #{problem}, and a zip file names the " \
                             "file within it in UTF-8")
      end
      private_class_method :written_entry_name

      # Returns [Hash] the options with the entry name within the zip defaulted to the name of the file
      # being written, without its directory or `.zip` extension, unless an entry name was supplied.
      # For example `"example.csv"` for `"reports/example.csv.zip.pgp"`.
      #
      # The entry is named in UTF-8, as a zip file names its entries, see .utf8_name: a file name in another
      # encoding is converted, and the bytes of one that are not valid in its encoding, such as `caf\xE9.csv.zip`
      # labeled as UTF-8, are replaced with U+FFFD, rather than writing bytes that a zip file says are UTF-8 and are not.
      def self.file_name_options(file_name, **options)
        return options if options[:entry_file_name]

        entry_file_name = entry_name(Utils::PathName.basename(file_name.to_s))
        entry_file_name ? options.merge(entry_file_name: entry_file_name) : options
      end

      # Returns [String] the supplied name of a file before its last `zip` extension that is followed only by
      # extensions that are not empty, such as `"a.zip.csv"` for `"a.zip.csv.zip.pgp"`, or nil when it has no such
      # extension, or no name before it.
      #
      # Looks at each part of the name once, so that a long name does not take quadratic time, as a Regexp that
      # backtracks over each `.zip` in the name does where Ruby does not memoize it, such as on JRuby.
      #
      # A name that is not valid in its encoding is split by its bytes, see `Utils.matchable`.
      def self.entry_name(name)
        parts = Utils.matchable(name).split(".", -1)
        index = parts.rindex { |part| part.empty? || part.casecmp?("zip") }
        return unless index&.positive? && !parts[index].empty?

        entry_name = parts[0...index].join(".")
        return if entry_name.empty?

        entry_name.force_encoding(name.encoding)
        utf8_name(entry_name)
      end
      private_class_method :entry_name

      # Returns [String] the supplied name in UTF-8, the encoding that a zip file names its entries in, since `zip_kit`
      # writes the bytes of a name as UTF-8. U+FFFD replaces each sequence of bytes that is not valid in its encoding,
      # and each character that UTF-8 does not have, so that only those are lost. A binary name is read as UTF-8.
      # A name in an encoding that Ruby cannot convert to UTF-8, such as Windows-1258, keeps its ASCII
      # characters, and U+FFFD replaces each of its other bytes.
      def self.utf8_name(name)
        return name.b.force_encoding(Encoding::UTF_8).scrub if [Encoding::UTF_8, Encoding::BINARY].include?(name.encoding)

        name.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      rescue Encoding::ConverterNotFoundError
        name.b.gsub(/[^\x00-\x7F]/n, "\u{FFFD}".b).force_encoding(Encoding::UTF_8)
      end
      private_class_method :utf8_name

      # Write a single file in Zip format to the supplied output stream
      #
      # Parameters
      #   output_stream [IO]
      #     Output stream to write to
      #
      #   entry_file_name: [String]
      #     Name of the file entry within the Zip file, which is written in UTF-8, converted from the encoding of the
      #     name. A binary name is read as UTF-8.
      #     Default: The file name without the `.zip` extension, otherwise "file"
      #
      # The stream supplied to the block responds to the methods of an IO that write, see `IOStreams::Writable`, and to
      # `#flush` and `#close`, see Stream.
      #
      # The output stream is not closed, since it belongs to the caller, also when the block closes the stream.
      #
      # The zip file is ended when the block returns, including when it leaves early, such as with `break`, so that
      # what was written is a complete zip file. It is not ended when the block raises, or its thread is killed, so
      # that the output is not a zip file that can be read, unless the block closed the stream first, which ends it at
      # once, see `Stream#close`.
      #
      # Note:
      #   This writer uses `zip_kit` rather than `rubyzip` on purpose. `rubyzip`'s
      #   `Zip::OutputStream` requires a seekable output: it seeks back to rewrite each
      #   entry's local header with the CRC and sizes once the entry is finished. That
      #   means it cannot write directly to a non-seekable destination (S3, SFTP, HTTP,
      #   a socket); the output would first have to be spooled to a temporary file and
      #   then copied across. `zip_kit` streams to non-seekable outputs by emitting
      #   data descriptors instead, so we can write straight to the output stream and
      #   avoid the temp file round-trip.
      def self.stream(output_stream, entry_file_name: nil)
        name   = written_entry_name(entry_file_name)
        zip    = ZipKit::Streamer.new(output_stream)
        io     = zip.write_deflated_file(name)
        stream = Stream.new(io, zip, output_stream)
        # ZipKit's block forms end the file, and the zip file, after their block without an `ensure`, so that leaving
        # the block early would leave the zip file without its central directory.
        Utils.finish_or_abort(finish: -> { stream.__send__(:finish) }, abort: -> { io.release_resources_on_failure! }) do
          yield(stream)
        end
      end

      # The stream that the writer yields: the writer of the file within the zip file, of `zip_kit`, with the methods of
      # an IO that write, see `IOStreams::Writable::Adapter`, whose `#flush` and `#close` flush the output stream, as
      # `IO#flush` flushes the IO, and `IO#close` flushes what it holds, and whose `#close` ends the zip file too, see
      # #close. Every other method is the gem's writer's own, as before IOStreams supplied these.
      class Stream < Writable::Adapter
        # Parameters
        #   entry_writer: [ZipKit::Streamer::Writable]
        #     The writer of the file within the zip file, which deflates the data written.
        #
        #   zip: [ZipKit::Streamer]
        #     The zip file, which the writer of the file within it writes to.
        #
        #   output: [IO]
        #     The output stream that the zip file is written to, which is flushed only when it has `#flush`.
        def initialize(entry_writer, zip, output)
          super(entry_writer)
          @zip    = zip
          @output = output
          @closed = false
          @failed = false
        end

        # Like `IO#flush`: flushes the output stream, when it has `#flush`, as a File does, while the stream of a format
        # that an application registers may not, which then holds the data that zlib's deflater has written so far, and
        # passes the flush on to the gem's writer first, when it has `#flush`, which `zip_kit` does not, up to version
        # 6.5.0 at least. Can be called at any time, including before anything is written. Returns self, as `IO#flush`
        # returns the IO.
        #
        # zlib's deflater writes the data compressed a block at a time, so that the data written since its last block,
        # which can be a few hundred KiB of text, is not in the output after a flush: it is written once more data
        # follows it, or when the zip file is ended. On JRuby, whose `Zlib::Deflate#deflate` returns nothing until the
        # deflater is flushed or finished, none of it is written until the zip file is ended. `zip_kit` gives no way to
        # write it sooner, which would take the deflater's own flush, as the `.gz` stream flushes.
        #
        # Raises IOError once the stream is closed, as `IO#flush` does.
        def flush
          raise(::IOError, "closed stream") if closed?

          entry_writer = __getobj__
          entry_writer.flush if entry_writer.respond_to?(:flush)
          @output.flush if @output.respond_to?(:flush)
          self
        end

        # Like `IO#close`: ends the file within the zip file, and the zip file, at once, writing its central directory,
        # so that the output holds a complete zip file of what was written, even when the block then raises, and flushes
        # the output stream, when it has `#flush`, as `IO#close` flushes what it holds, after which nothing more can be
        # written, and a write raises the gem's RuntimeError, as it did once the gem's writer was closed. Returns nil, as
        # `IO#close` does, and does nothing once the stream is closed. The writer ends the zip file itself once the
        # block returns, so the block need not close the stream.
        #
        # Unlike the gem's `#close`, which the stream passed `#close` on to, also ends the zip file, which was otherwise
        # ended only once the block returned, so not when it then raised.
        #
        # The stream is closed even when ending the zip file raises, such as when the output stream fails, as an IO is
        # closed when its `#close` raises, and the writer then raises once the block returns, see #finish.
        def close
          return if closed?

          @closed = true
          begin
            end_zip
          rescue Exception # rubocop:disable Lint/RescueException -- whatever stops the end of the zip file
            @failed = true
            raise
          end
          @output.flush if @output.respond_to?(:flush)
          nil
        end

        # Returns [true|false] whether the stream is closed, see #close, or the block of the writer has returned.
        def closed?
          @closed
        end

        private

        # Ends the file within the zip file, and the zip file, once the block returns, without flushing the output stream,
        # unless #close ended them. Raises IOError when #close failed to end them, even when the block rescued that
        # failure, so that what was written is not kept as a complete zip file, see `IOStreams::Utils.finish_or_abort`.
        def finish
          raise(::IOError, "The zip file is not complete, since ending it with #close failed") if @failed
          return if closed?

          @closed = true
          end_zip
        end

        def end_zip
          __getobj__.close
          @zip.close
        end

        # Raises IOError once #close failed to end the zip file, as an IO does once it is closed, since the gem's writer,
        # whose `#close` raised before it marked itself closed, would pass the data on to its deflater, which has ended.
        def write_data(data)
          raise(::IOError, "closed stream") if @failed

          super
        end
      end
    end
  end
end
