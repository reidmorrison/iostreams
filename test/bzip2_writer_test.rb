# frozen_string_literal: true

require_relative "test_helper"

class Bzip2WriterTest < Minitest::Test
  describe IOStreams::Bzip2::Writer do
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
          IOStreams::Bzip2::Writer.file(file_name) do |io|
            io.write(decompressed)
            io.write(decompressed)
            53_534
          end

        assert_equal 53_534, result

        File.open(file_name, "rb") do |file|
          io     = ::Bzip2::FFI::Reader.new(file)
          result = io.read
          temp_file.delete

          assert_equal decompressed + decompressed, result
        end
      end

      it "stream" do
        io_string = StringIO.new("".b)
        result    =
          IOStreams::Bzip2::Writer.stream(io_string) do |io|
            io.write(decompressed)
            io.write(decompressed)
            53_534
          end

        assert_equal 53_534, result

        io     = StringIO.new(io_string.string)
        rbzip2 = ::Bzip2::FFI::Reader.new(io)
        data   = rbzip2.read

        assert_equal decompressed + decompressed, data
      end

      it "leaves the supplied stream in its mode, rather than switching it to binary mode, as gzip does" do
        output = StringIO.new
        IOStreams.stream(output).stream(:bz2).write(decompressed)

        assert_equal Encoding::UTF_8, output.external_encoding
        assert_equal decompressed, IOStreams.stream(StringIO.new(output.string.b)).stream(:bz2).read
      end
    end

    describe "#flush of the stream supplied to a writer block" do
      # Which `Bzip2::FFI::Writer#flush` does not, leaving what it flushes in the buffer of the File.
      it "flushes the output stream" do
        output = Class.new(StringIO) do
          attr_reader :flushed

          # What was written when it was flushed.
          def flush
            @flushed = string.dup
            self
          end
        end.new(+"".b)

        IOStreams.stream(output).stream(:bz2).writer do |io|
          io.write("id,name\n")

          assert_same io, io.flush
          assert_equal output.string, output.flushed
          refute_empty output.flushed
        end
      end

      it "flushes what was written so far to the file of a path" do
        Dir.mktmpdir do |dir|
          file_name = File.join(dir, "people.csv.bz2")
          IOStreams.path(file_name).writer do |io|
            io.write("id,name\n")
            io.flush

            # The bzip2 data so far, which ends with a complete block.
            assert_equal "BZh", File.binread(file_name, 3)
            io.write("1,Jack\n")
          end

          assert_equal "id,name\n1,Jack\n", IOStreams.path(file_name).read
        end
      end
    end

    # test/stream_io_test.rb checks that #close ends the data at once for every stream.
    describe "#close of the stream supplied to a writer block" do
      let :output do
        Class.new(StringIO) do
          attr_reader :flushed

          # What was written when it was flushed.
          def flush
            @flushed = string.dup
            self
          end
        end.new(+"".b)
      end

      # Which `Bzip2::FFI::Writer#close` does not, leaving the end of the data in the buffer of the File.
      it "ends the bzip2 data at once, and flushes it to the output stream, which it leaves open" do
        IOStreams.stream(output).stream(:bz2).writer do |io|
          io.write("id,name\n")

          assert_nil io.close
          assert_predicate io, :closed?
          assert_equal output.string, output.flushed
          assert_equal "id,name\n", IOStreams.stream(StringIO.new(output.string)).stream(:bz2).read
          # Does nothing once the stream is closed, as `IO#close` does, where the gem's raises IOError.
          assert_nil io.close
          # As the gem's writer raises.
          error = assert_raises(IOError) { io.write("1,Jack\n") }

          assert_equal "closed stream", error.message
        end

        refute_predicate output, :closed?
      end

      it "closes the output stream with autoclose: true, which flushes it, without flushing it once closed" do
        IOStreams.stream(output).stream(:bz2, autoclose: true).writer do |io|
          io.write("id,name\n")

          assert_nil io.close
          assert_predicate output, :closed?
          assert_nil output.flushed
        end

        assert_equal "id,name\n", IOStreams.stream(StringIO.new(output.string)).stream(:bz2).read
      end
    end

    describe ".check" do
      it "accepts the block sizes and work factors of libbz2" do
        assert_nil IOStreams::Bzip2::Writer.check
        assert_nil IOStreams::Bzip2::Writer.check(autoclose: true, block_size: 1, work_factor: 0)
        assert_nil IOStreams::Bzip2::Writer.check(block_size: 9, work_factor: 250)
      end

      it "raises for a block size that libbz2 cannot compress with" do
        [0, 10, "9"].each do |block_size|
          error = assert_raises(ArgumentError) { IOStreams::Bzip2::Writer.check(block_size: block_size) }
          assert_equal "Invalid bzip2 block_size #{block_size.inspect}: supply an Integer from 1 (100k) to 9 (900k)", error.message
        end
      end

      it "raises for a work factor that libbz2 cannot compress with" do
        [-1, 251, 1.5].each do |work_factor|
          error = assert_raises(ArgumentError) { IOStreams::Bzip2::Writer.check(work_factor: work_factor) }
          assert_equal "Invalid bzip2 work_factor #{work_factor.inspect}: supply an Integer from 0 to 250, where 0 uses " \
                       "the default of libbz2", error.message
        end
      end

      it "raises from .stream too" do
        assert_raises(ArgumentError) { IOStreams::Bzip2::Writer.stream(StringIO.new("".b), block_size: 10) { |io| io.write(decompressed) } }
      end

      it "keeps an existing local file" do
        File.write(file_name, "precious")

        assert_raises(ArgumentError) { IOStreams.path(file_name).stream(:bz2, block_size: 10).write(decompressed) }
        assert_equal "precious", File.read(file_name)
      end

      # Bundler requires the version file of a gem from a `path:` or `git:` source as it evaluates its gemspec, which
      # defines the module `Bzip2::FFI`, but not the rest of the gem. The test helper loads the gem, so the check is
      # made in a process of its own.
      it "loads bzip2-ffi when only its version is loaded" do
        script = <<~RUBY
          require "bzip2/ffi/version"
          require "iostreams"
          require "stringio"
          output = StringIO.new("".b)
          IOStreams::Bzip2::Writer.stream(output) { |io| io.write("data") }
          print Bzip2::FFI::Reader.read(StringIO.new(output.string))
        RUBY

        assert_equal ["data"], run_script(script)
      end
    end
  end
end
