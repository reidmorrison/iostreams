# frozen_string_literal: true

require_relative "test_helper"

class ZstdWriterTest < Minitest::Test
  describe IOStreams::Zstd::Writer do
    let :temp_file do
      Tempfile.new("iostreams")
    end

    let :file_name do
      temp_file.path
    end

    let :decompressed do
      File.read(File.join(File.dirname(__FILE__), "files", "text.txt"))
    end

    after do
      temp_file.delete
    end

    describe ".file" do
      it "file" do
        result =
          IOStreams::Zstd::Writer.file(file_name) do |io|
            io.write(decompressed)
            io.write(decompressed)
            53_534
          end

        assert_equal 53_534, result
        assert_equal decompressed + decompressed, ZstdLibrary.decompress(File.binread(file_name))
      end

      it "stream" do
        io_string = StringIO.new("".b)
        result    =
          IOStreams::Zstd::Writer.stream(io_string) do |io|
            io.write(decompressed)
            io << decompressed
            53_534
          end

        assert_equal 53_534, result
        assert_equal decompressed + decompressed, ZstdLibrary.decompress(io_string.string)
      end
    end

    describe "#write" do
      it "returns the number of bytes written before compression" do
        IOStreams::Zstd::Writer.stream(StringIO.new("".b)) do |io|
          assert_equal 5, io.write("hello")
        end
      end

      it "does not end the frame when the block raises" do
        # Data that does not compress, so that some of the frame is written before the block raises.
        io_string = StringIO.new("".b)
        assert_raises(ArgumentError) do
          IOStreams::Zstd::Writer.stream(io_string) do |io|
            io.write(Random.new(1).bytes(1_000_000))
            raise ArgumentError, "failed"
          end
        end

        refute_predicate io_string, :closed?
        refute_empty io_string.string
        assert_raises(StandardError) { ZstdLibrary.decompress(io_string.string) }
      end

      it "ends the frame with the checksum of its content on JRuby, which zstd-ruby cannot write on MRI" do
        io_string = StringIO.new("".b)
        IOStreams::Zstd::Writer.stream(io_string) { |io| io.write(decompressed) }

        # Bit 2 of the frame header descriptor, which follows the 4 bytes of the magic number, flags the checksum.
        assert_equal defined?(JRuby) ? 1 : 0, io_string.string.getbyte(4)[2]
        assert_equal decompressed, ZstdLibrary.decompress(io_string.string)
      end

      it "compresses many small writes into one frame" do
        lines     = Array.new(10_000) { |i| "#{i},same text on every line\n" }
        io_string = StringIO.new("".b)
        IOStreams::Zstd::Writer.stream(io_string) { |io| lines.each { |line| io.write(line) } }

        assert_equal lines.join, ZstdLibrary.decompress(io_string.string)
        assert_operator io_string.string.bytesize, :<, lines.join.bytesize / 10
      end
    end

    # test/stream_io_test.rb checks that the stream flushes before anything is written, twice in a row, and within a
    # stream without #flush, and that #close ends the data at once, for every stream.
    describe "the stream supplied to a writer block" do
      # An output stream that counts its flushes, and records what was written when it was last flushed.
      let :output do
        Class.new(StringIO) do
          attr_reader :flushes, :flushed

          def flush
            @flushes = (@flushes || 0) + 1
            @flushed = string.dup
            self
          end
        end.new(+"".b)
      end

      # Returns [String] the first block of data decompressed from the supplied zstd data, whose frame is not ended yet,
      # which reading it all would raise for.
      def decompressed_so_far(data)
        IOStreams.stream(StringIO.new(data)).stream(:zst).reader { |io| io.readpartial(1_000_000) }
      end

      describe "#flush" do
        it "writes what was written so far, ending the block of zstd, and flushes the output stream each time" do
          IOStreams::Zstd::Writer.stream(output) do |io|
            assert_same io, io.flush
            assert_empty output.string

            io.write("id,name\n")
            before = output.string.bytesize

            assert_same io, io.flush
            assert_operator output.string.bytesize, :>, before
            assert_equal output.string, output.flushed
            assert_equal "id,name\n", decompressed_so_far(output.string)

            # Nothing new to flush.
            flushed = output.string.dup
            io.flush

            assert_equal flushed, output.string
            io.write("1,Jack\n")
          end

          assert_equal 3, output.flushes
          assert_equal "id,name\n1,Jack\n", ZstdLibrary.decompress(output.string)
        end

        it "raises IOError once the stream is closed, as IO#flush does" do
          IOStreams::Zstd::Writer.stream(output) do |io|
            io.close
            error = assert_raises(IOError) { io.flush }

            assert_equal "closed stream", error.message
          end
        end
      end

      describe "#close" do
        it "ends the frame at once, flushing it to the output stream, which it leaves open" do
          IOStreams::Zstd::Writer.stream(output) do |io|
            io.write("id,name\n")

            assert_nil io.close
            assert_predicate io, :closed?
            assert_equal output.string, output.flushed
            assert_equal "id,name\n", ZstdLibrary.decompress(output.string)
            assert_nil io.close
            [-> { io.write("a") }, -> { io.write }, -> { io << "a" }, -> { io.puts("a") }].each do |call|
              error = assert_raises(IOError) { call.call }

              assert_equal "closed stream", error.message
            end
          end

          refute_predicate output, :closed?
          assert_equal "id,name\n", ZstdLibrary.decompress(output.string)
        end

        it "writes an empty frame before anything is written" do
          IOStreams::Zstd::Writer.stream(output, &:close)

          assert_equal "", ZstdLibrary.decompress(output.string)
        end

        it "writes no other frame once ending the frame failed, raising instead when the block returns" do
          failing = Class.new(StringIO) do
            attr_accessor :failing

            def write(*)
              raise(Errno::ENOSPC) if failing

              super
            end
          end.new(+"".b)
          error = assert_raises(IOError) do
            IOStreams::Zstd::Writer.stream(failing) do |io|
              io.write("id,name\n")
              failing.failing = true
              assert_raises(Errno::ENOSPC) { io.close }
              assert_predicate io, :closed?
              failing.failing = false
            end
          end

          assert_equal "The zstd frame is not complete, since ending it with #close failed", error.message
          assert_empty failing.string
        end
      end
    end

    describe "level" do
      # Returns [String] the data compressed at the supplied level, or the default level when it is nil.
      def compress(data, level: nil)
        io_string = StringIO.new("".b)
        IOStreams::Zstd::Writer.stream(io_string, level: level) { |io| io.write(data) }
        io_string.string
      end

      it "compresses at the supplied level" do
        data = Array.new(20_000) { |i| "line #{i % 997},#{(i * 7919) % 104_729}\n" }.join

        # The frame does not record the level, but compressing the same data the same way at another level writes other
        # bytes, since zstd is deterministic.
        assert_equal compress(data), compress(data)
        refute_equal compress(data), compress(data, level: 19)
        assert_equal data, ZstdLibrary.decompress(compress(data, level: 19))
      end
    end

    describe ".check" do
      it "accepts the levels of zstd, including negative levels" do
        [nil, -131_072, -5, 0, 1, 22].each { |level| assert_nil IOStreams::Zstd::Writer.check(level: level) }
      end

      it "raises for a level that zstd cannot compress with" do
        [23, -131_073, "19", 1.5].each do |level|
          error = assert_raises(ArgumentError) { IOStreams::Zstd::Writer.check(level: level) }
          assert_equal "Invalid zstd level #{level.inspect}: supply an Integer from 1, the fastest, to 22, the best " \
                       "compression, 0 for the default, or a negative level, down to -131072, for faster compression",
                       error.message
        end
      end

      it "raises from .stream too" do
        assert_raises(ArgumentError) { IOStreams::Zstd::Writer.stream(StringIO.new("".b), level: 99) { |io| io.write(decompressed) } }
      end

      it "keeps an existing local file" do
        File.write(file_name, "precious")

        assert_raises(ArgumentError) { IOStreams.path(file_name).stream(:zst, level: "19").write(decompressed) }
        assert_equal "precious", File.read(file_name)
      end
    end
  end
end
