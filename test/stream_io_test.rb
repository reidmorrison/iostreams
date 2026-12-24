# frozen_string_literal: true

require_relative "test_helper"
require "csv"

# The stream supplied to a reader or writer block behaves like an IO whichever streams the data uses, since a path is
# configuration, so that code that reads or writes a `.gz` file still works when the file name changes to `.bz2`.
class StreamIOTest < Minitest::Test
  # Options needed to write and read each stream.
  STREAM_OPTIONS = {
    pgp: [{recipient: "receiver@example.org"}, {passphrase: "receiver_passphrase"}],
    gpg: [{recipient: "receiver@example.org"}, {passphrase: "receiver_passphrase"}]
  }.freeze

  # The streams whose writer yields a stream without `#close`: that of PGP, which writes to gpg, whose input ends once
  # the block returns. The test of `#close` requires it of every other stream.
  WITHOUT_CLOSE = %i[gpg pgp].freeze

  # The exception that each stream raises for a write once it is closed, where it is not IOError, as an IO raises:
  # that of the gem whose writer the stream is, or passed the write on to, before IOStreams gave it `#close`, such as
  # `Zlib::GzipWriter`, which also compresses `.enc` by default, and raises IOError on JRuby.
  GZIP_CLOSED_ERROR   = defined?(JRuby) ? IOError : Zlib::GzipFile::Error
  CLOSED_WRITE_ERRORS = {gz: GZIP_CLOSED_ERROR, gzip: GZIP_CLOSED_ERROR, enc: GZIP_CLOSED_ERROR, zip: RuntimeError}.freeze

  # A format that an application registers, whose reader yields a stream that responds only to
  # `#read(length = nil, outbuf = nil)`, and whose writer yields one that responds only to `#write`, which is all that
  # docs/extending.md asks of a format. It reads and writes the data as it is. Registered as `.bare` only while a test
  # runs, see #with_bare_format, so that the tests that check every registered stream do not see it.
  module BareFormat
    extend IOStreams::StreamFormat

    # Reads the stream below it.
    class Input
      def initialize(io)
        @io = io
      end

      def read(length = nil, outbuf = nil)
        @io.read(length, outbuf)
      end
    end

    # Writes to the stream below it, returning nil, since a format need not return what `IO#write` does.
    class Output
      def initialize(io)
        @io = io
      end

      def write(data)
        @io.write(data)
        nil
      end
    end

    class Reader < IOStreams::Reader
      def self.option_names
        []
      end

      def self.stream(input_stream)
        yield Input.new(input_stream)
      end
    end

    class Writer < IOStreams::Writer
      def self.option_names
        []
      end

      def self.stream(output_stream)
        yield Output.new(output_stream)
      end
    end

    def self.reader_class
      Reader
    end

    def self.writer_class
      Writer
    end

    def self.compressed?
      false
    end

    def self.encrypted?
      false
    end
  end

  # The helpers of the tests, which each `describe` includes, since it is a class of its own.
  module Helpers
    # Runs the block with BareFormat registered for `.bare`.
    def with_bare_format
      IOStreams.register_extension(:bare, BareFormat)
      yield
    ensure
      IOStreams.deregister_extension(:bare)
    end

    # Returns [Array] the result of the block, and the stream that the supplied reader or writer class yielded while the
    # block ran, when it was opened, see `IOStreams::StreamFormat#open_stream`.
    def with_yielded_stream(klass, &)
      yielded = nil
      open    = klass.method(:open)
      spy     = lambda do |*args, **kwargs, &block|
        open.call(*args, **kwargs) do |io|
          yielded = io
          block.call(io)
        end
      end
      [klass.stub(:open, spy, &), yielded]
    end

    # Runs the block with the supplied stream as the standard input, `$stdin`, which `Kernel#gets` reads when the
    # command line names no files, as the tests run.
    def with_stdin(stdin)
      original = $stdin
      $stdin   = stdin
      yield
    ensure
      $stdin = original
    end
  end

  describe "the stream supplied to a reader block" do
    include Helpers

    # More than one block of the data that most streams decompress at a time.
    let(:data) { Array.new(5000) { |i| "#{i},#{'x' * 20}\n" }.join }

    # Yields the stream that reads the data, once it is written through the named stream.
    def read_back(name, writer_options, reader_options, &)
      output = StringIO.new(+"".b)
      IOStreams.stream(output).stream(name, **writer_options).write(data)
      IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).reader(&)
    end

    # Every stream registered for a file name extension that both writes and reads.
    IOStreams.extensions.each_pair do |name, format|
      next unless format.reader_class && format.writer_class

      writer_options, reader_options = STREAM_OPTIONS.fetch(name, [{}, {}])

      it "reads parts of the data like an IO for the #{name.inspect} stream" do
        read_back(name, writer_options, reader_options) do |io|
          assert_equal "", io.read(0)
          refute_predicate io, :eof?

          buffer = +"data of an earlier read"

          assert_same buffer, io.read(10, buffer)
          assert_equal data[0, 10], buffer
          # Bytes, like the data read without a buffer, apart from a File, whose `#read` keeps the encoding of the buffer.
          assert_equal Encoding::BINARY, buffer.encoding unless io.is_a?(::File)

          part = io.readpartial(10)

          assert_includes 1..10, part.bytesize
          assert_equal data[10, part.bytesize], part

          offset = 10 + part.bytesize
          block  = io.read(70_000)

          assert_equal Encoding::BINARY, block.encoding
          assert_equal data[offset, 70_000], block
          assert_equal data[(offset + 70_000)..], io.read
        end
      end

      it "reads lines like an IO for the #{name.inspect} stream" do
        read_back(name, writer_options, reader_options) do |io|
          assert_equal "0,#{'x' * 20}\n", io.gets
          assert_equal "1,#{'x' * 20}", io.gets(chomp: true)
          assert_equal "2,", io.gets(",")

          lines = []
          io.each_line { |line| lines << line }

          assert_equal data.lines[2..].join, "2,#{lines.join}"
          assert_nil io.gets
          assert_raises(EOFError) { io.readline }
        end
      end

      it "reads the rest of the lines like IO#readlines for the #{name.inspect} stream" do
        read_back(name, writer_options, reader_options) do |io|
          assert_equal "0,#{'x' * 20}\n", io.gets
          assert_equal data.lines[1..], io.readlines
          assert_empty io.readlines
        end
      end

      it "is read by CSV for the #{name.inspect} stream, as an IO is" do
        rows = read_back(name, writer_options, reader_options) { |io| CSV.new(io).to_a }

        assert_equal 5000, rows.size
        assert_equal ["4999", "x" * 20], rows.last
      end

      it "reads the end of the data like an IO for the #{name.inspect} stream" do
        read_back(name, writer_options, reader_options) do |io|
          assert_equal data, io.read
          assert_predicate io, :eof?

          buffer = +"data of an earlier read"

          assert_nil io.read(10)
          assert_nil io.read(10, buffer)
          assert_empty buffer
          assert_equal "", io.read
          assert_raises(EOFError) { io.readpartial(10) }
        end
      end

      # Rather than write to the standard output, as the methods of `Kernel` of the same names do, or than wait for IOs,
      # as `Kernel#select` does.
      it "raises for the methods of an IO that write, rather than write to the standard output, for the " \
         "#{name.inspect} stream" do
        stdout, = capture_io do
          read_back(name, writer_options, reader_options) do |io|
            # A spreadsheet is read as the CSV text of a temp file, an IO, which raises IOError, as it is not open for
            # writing.
            expected = io.is_a?(::IO) ? IOError : NoMethodError

            assert_raises(expected) { io.puts("a") }
            assert_raises(expected) { io.print("a") }
            assert_raises(expected) { io.printf("%s", "a") }
            assert_raises(expected) { io.putc("a") }
            assert_raises(NoMethodError) { io.p("a") }
            assert_raises(NoMethodError) { io.pp("a") }
            assert_raises(NoMethodError) { io.select { true } } unless io.is_a?(::IO)

            assert_equal data, io.read
          end
        end

        assert_empty stdout
      end

      # The stream of a built-in format already has the methods of an IO, so it is not wrapped again.
      it "is the stream that the reader of the #{name.inspect} stream yields" do
        received, yielded = with_yielded_stream(format.reader_class) do
          read_back(name, writer_options, reader_options) { |io| io }
        end

        refute_nil yielded
        assert_same yielded, received
      end

      # The stream that a format of the application yields, see BareFormat, has the methods of an IO for the built-in
      # format above it too, some of which call more than `#read`, such as `.enc`, which calls `#eof?`.
      it "reads the #{name.inspect} stream from a format that an application registers" do
        output = StringIO.new(+"".b)
        with_bare_format do
          IOStreams.stream(output).stream(name, **writer_options).stream(:bare).write(data)
          received, yielded = with_yielded_stream(format.reader_class) do
            IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).stream(:bare).reader do |io|
              assert_equal data, io.read
              io
            end
          end

          assert_same yielded, received
        end
      end
    end

    # The encode stream, applied with #encoding, reads text, so what it reads is in the encoding of the text, rather
    # than bytes, and in whole characters.
    describe "with an encoding" do
      # More than one block of the data that the encode stream reads at a time, with characters of two bytes, so that
      # the blocks split them.
      let(:text) { Array.new(5000) { |i| "#{i},caf\u00e9 na\u00efve\n" }.join }

      # The encoding of the data and the stream that it is within, for: text that the encode stream checks, text that it
      # converts, and text that it reads from another stream.
      {
        "UTF-8"              => ["UTF-8", "UTF-8", nil],
        "Windows-1252:UTF-8" => ["Windows-1252:UTF-8", "Windows-1252", nil],
        "UTF-8 within a .gz" => ["UTF-8", "UTF-8", :gz]
      }.each_pair do |description, (encoding, external, stream)|
        # Yields the stream that reads the text, once it is written in the external encoding, within the stream.
        define_method(:read_text) do |&block|
          output = StringIO.new(+"".b)
          (stream ? IOStreams.stream(output).stream(stream) : IOStreams.stream(output).raw).write(text.encode(external).b)
          input = IOStreams.stream(StringIO.new(output.string))
          input = input.stream(stream) if stream
          input.encoding(encoding).reader(&block)
        end

        it "reads parts of the text like an IO for #{description}" do
          read_text do |io|
            assert_equal ["", Encoding::UTF_8], [io.read(0), io.read(0).encoding]
            refute_predicate io, :eof?

            buffer = +"data of an earlier read"

            assert_same buffer, io.read(10, buffer)
            assert_equal text.byteslice(0, 10), buffer
            assert_equal Encoding::UTF_8, buffer.encoding

            part = io.readpartial(10)

            assert_includes 1..10, part.bytesize
            assert_equal text.byteslice(10, part.bytesize), part

            # Whole characters, upto the length.
            offset = 10 + part.bytesize
            block  = io.read(70_000)

            assert_equal Encoding::UTF_8, block.encoding
            assert_equal text.byteslice(offset, 70_000).scrub(""), block
            assert_equal text.byteslice((offset + block.bytesize)..), io.read
          end
        end

        it "reads lines like an IO for #{description}" do
          read_text do |io|
            assert_equal "0,caf\u00e9 na\u00efve\n", io.gets
            assert_equal "1,caf\u00e9 na\u00efve", io.gets(chomp: true)
            assert_equal "2,", io.gets(",")

            lines = []
            io.each_line { |line| lines << line }

            assert_equal text.lines[2..].join, "2,#{lines.join}"
            assert_nil io.gets
            assert_raises(EOFError) { io.readline }
          end
        end

        it "reads the rest of the lines like IO#readlines for #{description}" do
          read_text do |io|
            assert_equal "0,caf\u00e9 na\u00efve\n", io.gets
            assert_equal text.lines[1..], io.readlines
            assert_empty io.readlines
          end
        end

        it "is read by CSV for #{description}, as an IO is" do
          rows = read_text { |io| CSV.new(io).to_a }

          assert_equal 5000, rows.size
          assert_equal ["4999", "caf\u00e9 na\u00efve"], rows.last
        end

        it "reads the end of the text like an IO for #{description}" do
          read_text do |io|
            assert_equal text, io.read
            assert_predicate io, :eof?

            buffer = +"data of an earlier read"

            assert_nil io.read(10)
            assert_nil io.read(10, buffer)
            assert_empty buffer
            assert_equal ["", Encoding::UTF_8], [io.read, io.read.encoding]
            assert_raises(EOFError) { io.readpartial(10) }
          end
        end
      end
    end

    it "reads like an IO for an uncompressed :enc stream" do
      read_back(:enc, {compress: false}, {}) do |io|
        assert_equal data[0, 10], io.readpartial(10)
        assert_equal data[10..], io.read
        assert_predicate io, :eof?
        assert_raises(EOFError) { io.readpartial(10) }
      end
    end
  end

  describe "the stream supplied to a writer block" do
    include Helpers

    # Every stream registered for a file name extension that both writes and reads.
    IOStreams.extensions.each_pair do |name, format|
      next unless format.reader_class && format.writer_class

      writer_options, reader_options = STREAM_OPTIONS.fetch(name, [{}, {}])

      it "responds to the methods of an IO that write for the #{name.inspect} stream" do
        output = StringIO.new(+"".b)
        IOStreams.stream(output).stream(name, **writer_options).writer do |io|
          assert_equal 8, io.write("id,", "name\n")
          assert_same io, io << "1," << "Jack\n"
          assert_nil io.print("2,", "Jill\n")
          assert_nil io.puts("3,Bob", ["4,Ann"])
          assert_nil io.printf("%<id>d,%<name>s\n", id: 5, name: "Zoe")
        end

        result = IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read

        assert_equal "id,name\n1,Jack\n2,Jill\n3,Bob\n4,Ann\n5,Zoe\n", result
      end

      # Rather than what the `#flush` of the writer of a gem within it returns: that writer, such as `Bzip2::FFI::Writer`,
      # which lacks the methods of an IO that the stream has, such as `#puts`, or nil, as `Zlib::GzipWriter` returns on
      # JRuby.
      it "returns itself from #flush, as IO#flush returns the IO, for the #{name.inspect} stream" do
        Dir.mktmpdir do |dir|
          path = IOStreams.path(dir, "people.#{name}")
          path = path.option(name, **writer_options) unless writer_options.empty?
          path.writer do |io|
            io.puts("id,name")
            flushed = io.flush

            assert_same io, flushed
            flushed.puts("1,Jack")
          end

          path = IOStreams.path(dir, "people.#{name}")
          path = path.option(name, **reader_options) unless reader_options.empty?

          assert_equal "id,name\n1,Jack\n", path.read
        end
      end

      # Writes the file named, flushing or closing as the block asks, and then reads it back.
      flush_and_read = lambda do |dir, file_name, &block|
        path = IOStreams.path(dir, file_name)
        path = path.option(name, **writer_options) unless writer_options.empty?
        path.writer(&block)

        path = IOStreams.path(dir, file_name)
        path = path.option(name, **reader_options) unless reader_options.empty?
        path.read
      end

      # As an IO is flushed whenever its `#flush` is called, so that code that flushes on a timer, or after each batch,
      # writes a file that reads back. On MRI the gzip stream, and the `.enc` stream, which compresses with it by default,
      # wrote a file that could not be read when flushed before the first write, and raised `Zlib::BufError` for a flush
      # with nothing new to flush, and the `.enc` stream raised `NoMethodError` within a stream without `#flush`. The
      # streams of zip, `.zst` and `.xlsx` had no `#flush`.
      it "flushes before anything is written, for the #{name.inspect} stream" do
        Dir.mktmpdir do |dir|
          result = flush_and_read.call(dir, "people.#{name}") do |io|
            io.flush
            io.puts("id,name")
            io.puts("1,Jack")
          end

          assert_equal "id,name\n1,Jack\n", result
        end
      end

      it "flushes twice in a row, before anything is written and after, for the #{name.inspect} stream" do
        Dir.mktmpdir do |dir|
          result = flush_and_read.call(dir, "people.#{name}") do |io|
            io.flush
            io.flush
            io.puts("id,name")
            io.flush

            assert_same io, io.flush
            io.puts("1,Jack")
            io.flush
            io.flush
            io.puts("2,Jill")
          end

          assert_equal "id,name\n1,Jack\n2,Jill\n", result
        end
      end

      # The stream of a format that an application registers need only have `#write`, see BareFormat.
      it "flushes within a stream that has no #flush, such as that of a format of the application, for the " \
         "#{name.inspect} stream" do
        Dir.mktmpdir do |dir|
          with_bare_format do
            result = flush_and_read.call(dir, "people.#{name}.bare") do |io|
              io.flush
              io.puts("id,name")

              assert_same io, io.flush
              io.puts("1,Jack")
            end

            assert_equal "id,name\n1,Jack\n", result
          end
        end
      end

      # As `IO#close` ends what was written, and flushes it, so that the file is complete while the block goes on, as a
      # gzip stream is, which `Zlib::GzipWriter#close` ends.
      unless WITHOUT_CLOSE.include?(name)
        it "ends the data at once with #close, leaving a complete file, for the #{name.inspect} stream" do
          Dir.mktmpdir do |dir|
            file_name = File.join(dir, "people.#{name}")
            path      = IOStreams.path(file_name)
            path      = path.option(name, **reader_options) unless reader_options.empty?
            # Without a line break at its end, which the stream holds until the data ends. A spreadsheet holds the rows
            # of the CSV text written to it, which read back as lines.
            expected = format == IOStreams::Xlsx ? "id,name\n1,Jack\n" : "id,name\n1,Jack"
            result   = flush_and_read.call(dir, "people.#{name}") do |io|
              io.puts("id,name")
              io.write("1,Jack")
              closed = io.close

              # symmetric-encryption 5 writes `.enc` itself, with a stream of its own, see
              # `IOStreams::SymmetricEncryption.writer_class`, whose `#close` returns the gem's writer, and does not
              # flush the file below.
              unless name == :enc && ::SymmetricEncryption.const_defined?(:IOStreams, false)
                assert_nil closed
                # Flushed to the file, which is complete without the end that the writer writes once the block returns.
                assert_equal expected, path.read
              end

              assert_predicate io, :closed?
              io.close
              assert_raises(CLOSED_WRITE_ERRORS.fetch(name, IOError)) { io.write("2,Jill\n") }
            end

            assert_equal expected, result
          end
        end

        it "keeps what #close ended when the block then raises, for the #{name.inspect} stream" do
          output = StringIO.new(+"".b)
          assert_raises(ArgumentError) do
            IOStreams.stream(output).stream(name, **writer_options).writer do |io|
              io.puts("id,name")
              io.close
              raise(ArgumentError, "The source failed")
            end
          end

          assert_equal "id,name\n", IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read
        end

        it "raises for a write once the block has returned, leaving the file complete, for the #{name.inspect} stream" do
          output = StringIO.new(+"".b)
          kept   = nil
          IOStreams.stream(output).stream(name, **writer_options).writer do |io|
            io.puts("id,name")
            kept = io
          end
          written = output.string.dup

          assert_raises(CLOSED_WRITE_ERRORS.fetch(name, IOError)) { kept.write("1,Jack\n" * 50_000) }
          assert_equal written, output.string
          assert_equal "id,name\n", IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read
        end

        # So that a path discards its file, see `IOStreams::Utils.finish_or_abort`, rather than keep one that is not
        # complete, as it would were the block to raise. Here the gem that writes `.bz2`, and on MRI that of `.gz`, which
        # also compresses `.enc`, raise as before: bzip2-ffi since it had ended this short data before the output stream
        # failed, and MRI's gzip for any request once ending its data failed. IOStreams raises IOError for the others, see
        # `IOStreams::Gzip::Writer::Stream#check_failure` and `IOStreams::Bzip2::Writer::Stream#check_failure`.
        it "raises once the block returns when #close failed, though the block rescued it, for the #{name.inspect} stream" do
          # symmetric-encryption 5 writes `.enc` itself, see `IOStreams::SymmetricEncryption.writer_class`, compressing
          # with a `Zlib::GzipWriter` of its own, which it ends again once the block returns.
          if defined?(JRuby) && name == :enc && ::SymmetricEncryption.const_defined?(:IOStreams, false)
            skip("On JRuby, symmetric-encryption 5 ends the gzip data again after #close failed, since JRuby's " \
                 "Zlib::GzipWriter#finish then raises nothing, and keeps the file when the output stream recovers")
          end

          output = Class.new(StringIO) do
            attr_accessor :failing

            def write(*)
              raise(Errno::ENOSPC) if failing

              super
            end
          end.new(+"".b)
          error = assert_raises(StandardError) do
            IOStreams.stream(output).stream(name, **writer_options).writer do |io|
              io.puts("id,name")
              output.failing = true
              assert_raises(Errno::ENOSPC) { io.close }
              next if %i[gz gzip enc bz2].include?(name)

              assert_predicate io, :closed?
              write_error = assert_raises(IOError) { io.write("1,Jack\n") }

              assert_equal "closed stream", write_error.message
            end
          end
          # bzip2-ffi loads only once its stream opens.
          expected = name == :bz2 ? ::Bzip2::FFI::Error::SequenceError : CLOSED_WRITE_ERRORS.except(:zip).fetch(name, IOError)

          assert_instance_of expected, error
          gem_raises = name == :bz2 || (!defined?(JRuby) && %i[gz gzip enc].include?(name))
          assert_match(/is not complete/, error.message) unless gem_raises
        end

        # Rather than an exception that the stream raises as the writer abandons the data, which would hold that of the
        # block only as its cause, as the gems that write `.gz` and `.bz2`, and compress `.enc`, raised for ending the
        # data again, see `IOStreams::Gzip::Writer::Stream#abandon`.
        it "raises the exception of the block when #close failed and the block did not rescue it, leaving the output " \
           "stream open, for the #{name.inspect} stream" do
          output = Class.new(StringIO) do
            attr_accessor :failing

            def write(*)
              raise(Errno::ENOSPC) if failing

              super
            end
          end.new(+"".b)
          raised = nil
          error  = assert_raises(Errno::ENOSPC) do
            IOStreams.stream(output).stream(name, **writer_options).writer do |io|
              io.puts("id,name")
              output.failing = true
              begin
                io.close
              rescue Errno::ENOSPC => e
                raised = e
                raise
              end
            end
          end

          assert_same raised, error
          refute_predicate output, :closed?
        end

        it "closes within a stream that has no #flush, such as that of a format of the application, for the " \
           "#{name.inspect} stream" do
          Dir.mktmpdir do |dir|
            with_bare_format do
              result = flush_and_read.call(dir, "people.#{name}.bare") do |io|
                io.puts("id,name")
                io.close
              end

              assert_equal "id,name\n", result
            end
          end
        end
      end

      # A String that IO#puts writes as it is, rather than as its #to_s.
      let(:subclass) do
        Class.new(String) do
          def to_s
            "not this"
          end
        end
      end

      # An object whose #to_s is not a String, which IO#puts writes as Object#to_s writes it.
      let(:not_text) do
        Class.new do
          def to_s
            nil
          end
        end.new
      end

      # A spreadsheet holds the rows of the lines written to it, as UTF-8 text, rather than bytes.
      unless format == IOStreams::Xlsx
        it "writes each object of #puts in its own encoding, like an IO in binary mode, for the #{name.inspect} stream" do
          # Not an empty Array, for which IO#puts writes a newline on JRuby, and nothing on MRI, as #puts does.
          objects = [
            "caf\xE9".b.force_encoding("Windows-1252"), nil, ["a", ["b\n"]], "c".encode("UTF-16LE"), "d\n".encode("UTF-16"),
            subclass.new("e"), not_text
          ]
          output = StringIO.new(+"".b)
          IOStreams.stream(output).stream(name, **writer_options).writer { |io| io.puts(*objects) }

          binary_io = StringIO.new(+"".b)
          binary_io.puts(*objects)

          assert_equal binary_io.string, IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read.b
        end
      end

      it "writes the text of each object, and the separators of #print, like an IO, for the #{name.inspect} stream" do
        # When it compresses, the writer of symmetric-encryption 5's format yields a `Zlib::GzipWriter`, which has every
        # method of an IO that writes, so IOStreams supplies none of them, and JRuby's own `Zlib::GzipWriter#print`
        # ignores `$,`, which is deprecated since Ruby 2.7.
        if name == :enc && defined?(JRuby) && writer_options.fetch(:compress, true) &&
           ::SymmetricEncryption.const_defined?(:IOStreams, false)
          skip("JRuby's Zlib::GzipWriter#print ignores $,")
        end

        # The separators are set only while #print writes, since `$,` also separates the values of `Array#join`, which
        # the gems of some streams call to build their output, such as that of a zip file.
        write = lambda do |io|
          with_print_separators(",", "\n") do
            assert_nil io.print("id", "name")
            assert_nil io.print(subclass.new("1"), "Jack")
          end
          io.write(subclass.new("2"), ",", not_text, "\n")
        end
        output    = StringIO.new(+"".b)
        binary_io = StringIO.new(+"".b)
        IOStreams.stream(output).stream(name, **writer_options).writer(&write)
        write.call(binary_io)

        assert_equal binary_io.string, IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read.b
      end

      # Rather than to the standard output, where the `.bz2` and zip streams, and `.enc` with `compress: false`, wrote it
      # before IOStreams 3.1, or raise NoMethodError, as the `.zst`, `.xlsx`, `.encrypted` and PGP streams did.
      it "writes the byte of an Integer and the first character of a String with #putc, like an IO, for the " \
         "#{name.inspect} stream" do
        output = StringIO.new(+"".b)
        stdout, = capture_io do
          IOStreams.stream(output).stream(name, **writer_options).writer do |io|
            text  = "abc"
            float = 98.9

            assert_same text, io.putc(text)
            # The low byte, 0x2C, ",".
            assert_equal 0x12C, io.putc(0x12C)
            assert_same float, io.putc(float)
            assert_equal 10, io.putc(10)
          end
        end

        assert_empty stdout
        assert_equal "a,b\n", IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read
      end

      # As `IO#putc` writes them on MRI, and `StringIO#putc` on every platform.
      it "writes the whole first character of a String with #putc, and nothing for an empty String, like an IO, for " \
         "the #{name.inspect} stream" do
        if name == :enc && writer_options.fetch(:compress, true) && ::SymmetricEncryption.const_defined?(:IOStreams, false)
          skip("symmetric-encryption 5 compresses `.enc` with a `Zlib::GzipWriter` of its own, which IOStreams does not " \
               "wrap, whose #putc writes only the first byte of a character, and raises TypeError for an empty String")
        end

        output = StringIO.new(+"".b)
        stdout, = capture_io do
          IOStreams.stream(output).stream(name, **writer_options).writer do |io|
            empty = ""

            assert_same empty, io.putc(empty)
            io.putc("été")
            io.putc("\n")
          end
        end

        assert_empty stdout
        assert_equal "é\n".b, IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read.b
      end

      # Rather than read the standard input, or the files that the command line names, as the methods of `Kernel` of the
      # same names do, which the `.gz`, `.bz2`, zip and `.enc` streams called before IOStreams 3.1, or than wait for IOs,
      # as `Kernel#select` does.
      it "raises NoMethodError for the methods of an IO that read, rather than read the standard input, for the " \
         "#{name.inspect} stream" do
        stdin  = StringIO.new("not this\n")
        output = StringIO.new(+"".b)
        stdout, = capture_io do
          with_stdin(stdin) do
            IOStreams.stream(output).stream(name, **writer_options).writer do |io|
              io.puts("id")

              assert_raises(NoMethodError) { io.gets }
              assert_raises(NoMethodError) { io.readline }
              assert_raises(NoMethodError) { io.readlines }
              assert_raises(NoMethodError) { io.select { true } }
              assert_raises(NoMethodError) { io.p("a") }
              assert_raises(NoMethodError) { io.pp("a") }
            end
          end
        end

        assert_empty stdout
        assert_equal 0, stdin.pos
        assert_equal "id\n", IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read
      end

      it "writes nothing for an empty string, like an IO, for the #{name.inspect} stream" do
        output = StringIO.new(+"".b)
        IOStreams.stream(output).stream(name, **writer_options).writer do |io|
          assert_equal 0, io.write("")
          assert_equal 3, io.write("", "id\n", "")
          assert_same io, io << ""
          assert_nil io.print("")
        end

        assert_equal "id\n", IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read
      end

      # The stream of a built-in format already has the methods of an IO, so it is not wrapped again.
      it "is the stream that the writer of the #{name.inspect} stream yields" do
        received, yielded = with_yielded_stream(format.writer_class) do
          IOStreams.stream(StringIO.new(+"".b)).stream(name, **writer_options).writer do |io|
            io.write("id\n")
            io
          end
        end

        refute_nil yielded
        assert_same yielded, received
      end

      # The stream that a format of the application yields, see BareFormat, has the methods of an IO for the built-in
      # format above it too.
      it "writes the #{name.inspect} stream to a format that an application registers" do
        output = StringIO.new(+"".b)
        with_bare_format do
          received, yielded = with_yielded_stream(format.writer_class) do
            IOStreams.stream(output).stream(name, **writer_options).stream(:bare).writer do |io|
              io.puts("id,name")
              io << "1,Jack\n"
              io
            end
          end

          assert_same yielded, received
        end

        assert_equal "id,name\n1,Jack\n", IOStreams.stream(StringIO.new(output.string)).stream(name, **reader_options).read
      end
    end

    it "writes nothing for an empty string, like an IO, for an uncompressed :enc stream" do
      output = StringIO.new(+"".b)
      IOStreams.stream(output).stream(:enc, compress: false).writer do |io|
        assert_equal 0, io.write("")
        io << "id\n" << ""
      end

      assert_equal "id\n", IOStreams.stream(StringIO.new(output.string)).stream(:enc).read
    end

    it "responds to the methods of an IO that write for an uncompressed :enc stream" do
      output = StringIO.new(+"".b)
      IOStreams.stream(output).stream(:enc, compress: false).writer do |io|
        assert_equal 8, io.write("id,", "name\n")
        assert_same io, io << "1," << "Jack\n"
        assert_nil io.print("2,", "Jill\n")
        assert_nil io.puts("3,Bob", ["4,Ann"])
        assert_nil io.printf("%<id>d,%<name>s\n", id: 5, name: "Zoe")
      end

      assert_equal "id,name\n1,Jack\n2,Jill\n3,Bob\n4,Ann\n5,Zoe\n", IOStreams.stream(StringIO.new(output.string)).stream(:enc).read
    end

    # Rather than write what is to be encrypted to the standard output, as symmetric-encryption 4's stream did before
    # IOStreams 3.1, or read the standard input.
    it "writes with #putc, and raises NoMethodError for the methods of an IO that read, for an uncompressed :enc stream" do
      stdin  = StringIO.new("not this\n")
      output = StringIO.new(+"".b)
      stdout, = capture_io do
        with_stdin(stdin) do
          IOStreams.stream(output).stream(:enc, compress: false).writer do |io|
            text = "été"

            assert_same text, io.putc(text)
            assert_equal "", io.putc("")
            assert_equal 0x12C, io.putc(0x12C)
            io.putc(10)

            assert_raises(NoMethodError) { io.gets }
            assert_raises(NoMethodError) { io.readlines }
          end
        end
      end

      assert_empty stdout
      assert_equal 0, stdin.pos
      assert_equal "é,\n".b, IOStreams.stream(StringIO.new(output.string)).stream(:enc).read.b
    end

    # As Ruby converts what `IO#putc` writes to an IO with an external encoding, such as `File.open(name, "w:UTF-16LE")`:
    # a character of a String, and the byte of an ASCII character, while the encode stream takes any other byte to be in
    # the encoding that it writes, see `IOStreams::Encode::Writer`.
    it "converts what #putc writes to the encoding set with #encoding" do
      output = StringIO.new(+"".b)
      IOStreams.stream(output).encoding("UTF-16LE").writer do |io|
        io.write("a")
        io.putc(10)
        io.putc("été")
      end

      assert_equal "a\x00\n\x00\xE9\x00".b, output.string

      output = StringIO.new(+"".b)
      IOStreams.stream(output).encoding("Windows-1252").writer do |io|
        io.putc("été")
        io.putc(0xE9)
        io.putc(0x141)
      end

      assert_equal "\xE9\xE9A".b, output.string
    end

    # Rather than the output stream below it, which `SymmetricEncryption::Writer#flush` returns, so that what was written
    # to it was not encrypted.
    it "returns itself from #flush, as IO#flush returns the IO, for an uncompressed :enc stream" do
      Dir.mktmpdir do |dir|
        path = IOStreams.path(dir, "people.csv.enc")
        path.option(:enc, compress: false).writer do |io|
          io.puts("id,name")

          assert_same io, io.flush
          io.flush.puts("1,Jack")
        end

        refute_includes File.binread(File.join(dir, "people.csv.enc")), "Jack"
        assert_equal "id,name\n1,Jack\n", path.read
      end
    end

    # `SymmetricEncryption::Writer#flush` calls the `#flush` of the stream below it without asking whether it has one.
    it "flushes an uncompressed :enc stream within a stream that has no #flush, such as that of a format of the " \
       "application" do
      Dir.mktmpdir do |dir|
        with_bare_format do
          path = IOStreams.path(dir, "people.csv.enc.bare")
          path.option(:enc, compress: false).writer do |io|
            io.puts("id,name")

            assert_same io, io.flush
            io.puts("1,Jack")
          end

          assert_equal "id,name\n1,Jack\n", path.read
        end
      end
    end
  end

  # The format yields a stream with only `#read` or `#write`, which IOStreams gives the other methods of an IO, so that
  # code written for a `.gz` file keeps working when the file name names a format that an application registers.
  describe "the stream of a format that an application registers" do
    include Helpers

    let(:text) { "id,name\n1,Jack\n2,Jill\n3,Bob\n" }

    it "responds to the methods of an IO that write" do
      output = StringIO.new(+"".b)
      with_bare_format do
        IOStreams.stream(output).stream(:bare).writer do |io|
          assert_instance_of IOStreams::Writable::Supplement, io
          assert_equal 8, io.write("id,", "name\n")
          assert_same io, io << "1," << "Jack\n"
          assert_nil io.print("2,", "Jill\n")
          assert_nil io.puts("3,Bob", ["4,Ann"])
          assert_nil io.printf("%<id>d,%<name>s\n", id: 5, name: "Zoe")
        end
      end

      assert_equal "id,name\n1,Jack\n2,Jill\n3,Bob\n4,Ann\n5,Zoe\n", output.string
    end

    # Rather than write to the standard output, or read the standard input, as the methods of `Kernel` of the same names
    # do, which `Delegator#method_missing` calls for a method that the stream that it wraps lacks.
    it "writes with #putc, and raises NoMethodError for the methods of an IO that read, rather than read the standard " \
       "input" do
      stdin  = StringIO.new("not this\n")
      output = StringIO.new(+"".b)
      stdout, = capture_io do
        with_stdin(stdin) do
          with_bare_format do
            IOStreams.stream(output).stream(:bare).writer do |io|
              assert_instance_of IOStreams::Writable::Supplement, io
              assert_equal 0x141, io.putc(0x141)
              assert_equal "é", io.putc("é")
              assert_equal "", io.putc("")
              refute_respond_to io, :gets
              assert_raises(NoMethodError) { io.gets }
              assert_raises(NoMethodError) { io.readline }
              assert_raises(NoMethodError) { io.readlines }
              assert_raises(NoMethodError) { io.select { true } }
              assert_raises(NoMethodError) { io.p("a") }
              assert_raises(NoMethodError) { io.pp("a") }
            end
          end
        end
      end

      assert_empty stdout
      assert_equal 0, stdin.pos
      assert_equal "Aé".b, output.string
    end

    it "raises NoMethodError for the methods of an IO that write, rather than write to the standard output" do
      stdout, = capture_io do
        with_bare_format do
          IOStreams.stream(StringIO.new(text)).stream(:bare).reader do |io|
            assert_instance_of IOStreams::ChunkReader::Supplement, io
            refute_respond_to io, :puts
            error = assert_raises(NoMethodError) { io.puts("a") }

            assert_equal :puts, error.name
            assert_same io, error.receiver
            assert_raises(NoMethodError) { io.print("a") }
            assert_raises(NoMethodError) { io.printf("%s", "a") }
            assert_raises(NoMethodError) { io.putc("a") }
            assert_raises(NoMethodError) { io.p("a") }
            assert_raises(NoMethodError) { io.pp("a") }
            assert_raises(NoMethodError) { io.select { true } }
            assert_equal "id,name\n", io.gets
          end
        end
      end

      assert_empty stdout
    end

    # So that a method of IO that `Kernel` also has, which Ruby adds to IO, also raises.
    it "raises NoMethodError for every method of an IO that Kernel also has" do
      assert_empty((IO.public_instance_methods & Kernel.private_instance_methods) -
                   IOStreams::Delegation::STANDARD_STREAM_METHODS)
    end

    it "responds to the methods of an IO that read" do
      with_bare_format do
        IOStreams.stream(StringIO.new(text)).stream(:bare).reader do |io|
          assert_instance_of IOStreams::ChunkReader::Supplement, io
          refute_predicate io, :eof?
          assert_equal "id,name\n", io.gets
          assert_equal "1,Jack\n", io.readline
          assert_equal "2,", io.read(2)
          assert_equal "J", io.readpartial(1)

          lines = []
          io.each_line { |line| lines << line }

          assert_equal ["ill\n", "3,Bob\n"], lines
        end

        IOStreams.stream(StringIO.new(text)).stream(:bare).reader do |io|
          assert_equal "id,name\n", io.gets
          assert_equal ["1,Jack\n", "2,Jill\n", "3,Bob\n"], io.readlines
        end

        rows = IOStreams.stream(StringIO.new(text)).stream(:bare).reader { |io| CSV.new(io).to_a }

        assert_equal [%w[id name], %w[1 Jack], %w[2 Jill], %w[3 Bob]], rows
      end
    end

    it "reads the end of the data like an IO" do
      with_bare_format do
        IOStreams.stream(StringIO.new(text)).stream(:bare).reader do |io|
          assert_equal text, io.read
          assert_predicate io, :eof?
          assert_nil io.gets
          assert_raises(EOFError) { io.readline }
          assert_empty io.readlines
          assert_equal "", io.read
          assert_nil io.read(10)
          assert_raises(EOFError) { io.readpartial(10) }
        end
      end
    end

    it "reads and writes a path whose file name names the format, in each mode" do
      Dir.mktmpdir do |dir|
        with_bare_format do
          path = IOStreams.path(dir, "people.csv.bare")
          path.writer do |io|
            io.puts("name,login")
            io << "Jack,jjones\n"
          end

          assert_equal "name,login\nJack,jjones\n", File.read(File.join(dir, "people.csv.bare"))
          assert_equal "name,login\n", path.reader(&:gets)

          records = []
          path.each(:hash) { |record| records << record }

          assert_equal [{"name" => "Jack", "login" => "jjones"}], records

          path.writer(:hash) { |io| io << {"name" => "Jill", "login" => "jsmith"} }
          lines = []
          path.each(:line) { |line| lines << line }

          assert_equal ["name,login", "Jill,jsmith"], lines
        end
      end
    end

    it "is copied to, as IO.copy_stream needs the number of bytes that each #write returns" do
      Dir.mktmpdir do |dir|
        with_bare_format do
          File.write(File.join(dir, "people.csv"), text)
          path = IOStreams.path(dir, "people.csv.bare")
          path.copy_from(IOStreams.path(dir, "people.csv"))

          assert_equal text, File.read(File.join(dir, "people.csv.bare"))
        end
      end
    end

    it "keeps what was written when the writer block leaves with break" do
      Dir.mktmpdir do |dir|
        with_bare_format do
          path   = IOStreams.path(dir, "people.csv.bare")
          result = path.writer do |io|
            io.puts("name,login")
            break :stopped
          end

          assert_equal :stopped, result
          assert_equal "name,login\n", File.read(File.join(dir, "people.csv.bare"))

          line = path.reader do |io|
            break io.gets
          end

          assert_equal "name,login\n", line
        end
      end
    end

    it "gives the methods of an IO to the format closest to the application, above a built-in one" do
      output = StringIO.new(+"".b)
      with_bare_format do
        IOStreams.stream(output).stream(:bare).stream(:gz).writer do |io|
          assert_instance_of IOStreams::Writable::Supplement, io
          io.puts("id,name")
        end

        IOStreams.stream(StringIO.new(output.string)).stream(:bare).stream(:gz).reader do |io|
          assert_instance_of IOStreams::ChunkReader::Supplement, io
          assert_equal "id,name\n", io.gets
          assert_predicate io, :eof?
        end
      end

      assert_equal "id,name\n", IOStreams.stream(StringIO.new(output.string)).stream(:gz).read
    end

    it "is read and written through the encode stream, which has the methods of an IO, with #encoding" do
      output = StringIO.new(+"".b)
      with_bare_format do
        IOStreams.stream(output).stream(:bare).encoding("Windows-1252").writer do |io|
          assert_instance_of IOStreams::Encode::Writer, io
          io.puts("café")
        end

        assert_equal "caf\xE9\n".b, output.string

        IOStreams.stream(StringIO.new(output.string)).stream(:bare).encoding("Windows-1252:UTF-8").reader do |io|
          assert_instance_of IOStreams::Encode::Reader, io
          assert_equal "café\n", io.gets
        end
      end
    end

    describe "IOStreams::Writable::Supplement.for" do
      it "wraps a stream that responds to #write alone, though Kernel gives every object a private #puts" do
        stream = BareFormat::Output.new(StringIO.new)

        assert_respond_to stream, :puts, include_all: true
        refute_respond_to stream, :puts
        assert_instance_of IOStreams::Writable::Supplement, IOStreams::Writable::Supplement.for(stream)
      end

      it "keeps the other methods of the stream that it wraps" do
        stream = Class.new(BareFormat::Output) do
          def flush
            :flushed
          end
        end.new(StringIO.new)

        assert_equal :flushed, IOStreams::Writable::Supplement.for(stream).flush
      end

      it "keeps the methods of an IO that write that the stream has, and supplies the others with its #write" do
        output = StringIO.new
        stream = Class.new(BareFormat::Output) do
          def puts(*lines)
            lines.each { |line| write("#{line}\r\n") }
            nil
          end
        end.new(output)
        supplement = IOStreams::Writable::Supplement.for(stream)

        assert_nil supplement.puts("a")
        assert_nil supplement.printf("%<id>d\n", id: 1)
        assert_same supplement, supplement << "b" << "\n"
        assert_nil supplement.print("c", "\n")
        assert_equal "a\r\n1\nb\nc\n", output.string
      end

      it "keeps the #putc of the stream, and the methods of an IO that read that it has" do
        output = StringIO.new
        stream = Class.new(BareFormat::Output) do
          def putc(object)
            write("<#{object}>")
            object
          end

          def gets
            "its own line\n"
          end
        end.new(output)
        supplement = IOStreams::Writable::Supplement.for(stream)

        assert_equal "a", supplement.putc("a")
        assert_equal "its own line\n", supplement.gets
        assert_equal "<a>", output.string
      end

      it "returns itself in place of the stream that a method of the stream returns, as IO#<< returns the IO" do
        output = StringIO.new
        stream = Class.new(BareFormat::Output) do
          def <<(data)
            write(data)
            self
          end

          def flush
            self
          end
        end.new(output)
        supplement = IOStreams::Writable::Supplement.for(stream)

        assert_same supplement, supplement << "1," << "Jack\n"
        assert_nil((supplement << "2,").puts("Jill"))
        assert_same supplement, supplement.flush
        assert_equal "1,Jack\n2,Jill\n", output.string
      end

      it "writes one String with the stream's own #write, and the text of anything else, as IO#write does" do
        output     = StringIO.new
        supplement = IOStreams::Writable::Supplement.for(BareFormat::Output.new(output))

        # The number of bytes, as `IO#write` returns, though the stream's `#write` returns nil.
        assert_equal 1, supplement.write("a")
        assert_equal 2, supplement.write(1, nil, "\n", "")
        assert_equal "a1\n", output.string
      end

      it "returns a stream that already has the methods of an IO that write as it is" do
        string_io  = StringIO.new
        supplement = IOStreams::Writable::Supplement.new(BareFormat::Output.new(string_io))

        assert_same string_io, IOStreams::Writable::Supplement.for(string_io)
        assert_same $stderr, IOStreams::Writable::Supplement.for($stderr)
        assert_same supplement, IOStreams::Writable::Supplement.for(supplement)
      end

      it "returns a stream that does not respond to #write as it is" do
        rows = []

        assert_same rows, IOStreams::Writable::Supplement.for(rows)
      end
    end

    describe "IOStreams::ChunkReader::Supplement.for" do
      it "wraps a stream that responds to #read alone, though Kernel gives every object a private #gets" do
        stream = BareFormat::Input.new(StringIO.new)

        assert_respond_to stream, :gets, include_all: true
        refute_respond_to stream, :gets
        assert_instance_of IOStreams::ChunkReader::Supplement, IOStreams::ChunkReader::Supplement.for(stream)
      end

      it "keeps the other methods of the stream that it wraps" do
        stream = Class.new(BareFormat::Input) do
          def close
            :closed
          end
        end.new(StringIO.new)

        assert_equal :closed, IOStreams::ChunkReader::Supplement.for(stream).close
      end

      it "passes on a method of an IO that writes that the stream has" do
        stream = Class.new(BareFormat::Input) do
          def puts(*)
            :its_own
          end
        end.new(StringIO.new)

        assert_equal :its_own, IOStreams::ChunkReader::Supplement.for(stream).puts("a")
      end

      it "keeps the methods of an IO that read that the stream has, until a method that it supplies reads a block" do
        stream = Class.new(BareFormat::Input) do
          def gets(...)
            @io.gets(...)
          end

          def eof?
            @io.eof?
          end

          def pos
            @io.pos
          end

          def rewind
            @io.rewind
          end
        end.new(StringIO.new("caf\u00e9\nb\n"))
        supplement = IOStreams::ChunkReader::Supplement.for(stream)
        line       = supplement.gets

        assert_equal ["caf\u00e9\n", Encoding::UTF_8], [line, line.encoding]
        assert_equal 6, supplement.pos
        assert_equal 0, supplement.rewind
        assert_equal "caf\u00e9\n", supplement.gets
        # `#readpartial` reads the rest of the stream, which its own `#eof?` and `#gets` would then skip.
        assert_equal "b", supplement.readpartial(1)
        refute_predicate supplement, :eof?
        assert_equal "\n", supplement.gets
        assert_predicate supplement, :eof?
      end

      it "reads the lines of #each_line and #readlines itself, whatever the arguments of the stream's own #gets" do
        stream = Class.new(BareFormat::Input) do
          def gets(separator = $/)
            @io.gets(separator)
          end
        end
        lines = []
        IOStreams::ChunkReader::Supplement.for(stream.new(StringIO.new(text))).each_line { |line| lines << line }

        assert_equal text.lines, lines
        assert_equal text.lines, IOStreams::ChunkReader::Supplement.for(stream.new(StringIO.new(text))).readlines
      end

      it "returns itself in place of the stream that a method of the stream returns, as IO#each_line returns the IO" do
        stream = Class.new(BareFormat::Input) do
          def each_line(...)
            @io.each_line(...)
            self
          end

          def binmode
            self
          end
        end.new(StringIO.new(text))
        supplement = IOStreams::ChunkReader::Supplement.for(stream)
        lines      = []

        assert_same supplement, supplement.binmode
        assert_same(supplement, supplement.each_line { |line| lines << line })
        assert_equal text.lines, lines
      end

      it "reads with the stream's own #read, which keeps the encoding of its text" do
        data = IOStreams::ChunkReader::Supplement.for(BareFormat::Input.new(StringIO.new("caf\u00e9"))).read

        assert_equal ["caf\u00e9", Encoding::UTF_8], [data, data.encoding]
      end

      it "reads a stream whose #read takes only a length, also within a delegator" do
        klass = Class.new do
          def initialize(io)
            @io = io
          end

          def read(length = nil)
            @io.read(length)
          end
        end
        [klass.new(StringIO.new(text)), SimpleDelegator.new(klass.new(StringIO.new(text)))].each do |stream|
          supplement = IOStreams::ChunkReader::Supplement.for(stream)

          assert_equal "id,name\n", supplement.gets
          assert_equal text.lines[1..], supplement.readlines
        end
      end

      it "raises IOError like an IO once the stream is closed" do
        string_io = StringIO.new(text)
        stream    = Class.new(BareFormat::Input) do
          define_method(:closed?) { string_io.closed? }
        end.new(string_io)
        supplement = IOStreams::ChunkReader::Supplement.for(stream)

        assert_equal "id,name\n", supplement.gets
        string_io.close

        assert_predicate supplement, :closed?
        assert_raises(IOError) { supplement.gets }
      end

      it "returns a stream that already has the methods of an IO that read as it is" do
        string_io    = StringIO.new(text)
        block_reader = IOStreams::BlockReader.new(BareFormat::Input.new(string_io))
        supplement   = IOStreams::ChunkReader::Supplement.new(BareFormat::Input.new(string_io))

        assert_same string_io, IOStreams::ChunkReader::Supplement.for(string_io)
        assert_same $stdin, IOStreams::ChunkReader::Supplement.for($stdin)
        assert_same block_reader, IOStreams::ChunkReader::Supplement.for(block_reader)
        assert_same supplement, IOStreams::ChunkReader::Supplement.for(supplement)
      end

      it "returns a stream that does not respond to #read as it is" do
        rows = [%w[id name]]

        assert_same rows, IOStreams::ChunkReader::Supplement.for(rows)
      end
    end
  end

  # What it writes is compared with what `StringIO#putc` writes, which writes what `IO#putc` writes on MRI on every
  # platform, while on JRuby `IO#putc` of a File writes only the first byte of a character of several bytes.
  describe "IOStreams::Writable#putc" do
    # A stream that includes Writable, which keeps what each write writes, with its encoding.
    let(:stream) do
      Class.new do
        include IOStreams::Writable

        attr_reader :written

        def initialize
          @written = []
        end

        private

        def write_data(data)
          @written << data
          data.bytesize
        end
      end.new
    end

    it "writes what IO#putc writes, and returns the object" do
      to_int = Class.new { def to_int = 66 }.new
      # Whose own `#[]` IO#putc does not call.
      subclass = Class.new(String) { def [](*) = "not this" }.new("qr")
      objects  = [
        65, 0x141, -1, 255, (2**31) - 1, -2**31, 66.9, Rational(131, 2), to_int, "abc", "é", "", subclass, "\xFFa",
        "\xE9t\xE9".b.force_encoding("Windows-1252"), "ab".encode("UTF-16LE"), "\xE9".b
      ]
      objects.each do |object|
        string_io = StringIO.new(+"".b)
        string_io.putc(object)

        assert_same object, stream.putc(object)
        assert_equal string_io.string, stream.written.last.b, "for #{object.inspect}"
      end
    end

    # So that a writer of text, such as the encode stream, converts an ASCII character, as Ruby converts it for an IO
    # with an external encoding, and takes any other byte to be in the encoding that it writes.
    it "writes the first character of a String in its encoding, and the byte of an Integer as US-ASCII text or as " \
       "binary data" do
      stream.putc("été")
      stream.putc("\xE9t\xE9".b.force_encoding("Windows-1252"))
      stream.putc("ab".encode("UTF-16LE"))
      stream.putc(0x141)
      stream.putc(0xE9)

      assert_equal ["é", "\xE9".b.force_encoding("Windows-1252"), "a".encode("UTF-16LE"), "A", "\xE9".b], stream.written
      assert_equal [Encoding::UTF_8, Encoding::Windows_1252, Encoding::UTF_16LE, Encoding::US_ASCII, Encoding::BINARY],
                   stream.written.map(&:encoding)
    end

    # As IO#putc raises, also for an object that converts to a String, which it takes as it takes no other than an
    # Integer.
    it "raises like IO#putc for an object that is neither a String nor converts to an Integer, or too large" do
      to_str = Class.new { def to_str = "a" }.new
      [nil, Object.new, :a, true, to_str, 2**31, (-2**31) - 1, 2**64].each do |object|
        expected = assert_raises(TypeError, RangeError) { StringIO.new(+"".b).putc(object) }
        error    = assert_raises(expected.class) { stream.putc(object) }

        assert_equal expected.message, error.message
      end
      assert_empty stream.written
    end
  end
end
