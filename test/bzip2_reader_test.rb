# frozen_string_literal: true

require_relative "test_helper"

class Bzip2ReaderTest < Minitest::Test
  describe IOStreams::Bzip2::Reader do
    let :file_name do
      File.join(File.dirname(__FILE__), "files", "text.txt.bz2")
    end

    let :decompressed do
      File.read(File.join(File.dirname(__FILE__), "files", "text.txt"))
    end

    describe ".file" do
      it "decompresses the file of the supplied name" do
        result = IOStreams::Bzip2::Reader.file(file_name, &:read)

        assert_equal decompressed, result
      end
    end

    describe ".stream" do
      it "decompresses the supplied stream" do
        result = File.open(file_name) do |file|
          IOStreams::Bzip2::Reader.stream(file, &:read)
        end

        assert_equal decompressed, result
      end

      it "leaves the supplied stream in its mode, rather than switching it to binary mode, as gzip does" do
        input  = StringIO.new(File.binread(file_name).force_encoding(Encoding::UTF_8))
        result = IOStreams::Bzip2::Reader.stream(input, &:read)

        assert_equal decompressed, result
        assert_equal Encoding::UTF_8, input.external_encoding
        File.open(file_name) do |file|
          IOStreams::Bzip2::Reader.stream(file, &:read)

          refute_predicate file, :binmode?
        end
      end

      # Bundler requires the version file of a gem from a `path:` or `git:` source as it evaluates its gemspec, which
      # defines the module `Bzip2::FFI`, but not the rest of the gem. The test helper loads the gem, so the stream is
      # read in a process of its own.
      it "loads bzip2-ffi when only its version is loaded" do
        script = <<~RUBY
          require "bzip2/ffi/version"
          require "iostreams"
          print File.open(#{file_name.inspect}) { |file| IOStreams::Bzip2::Reader.stream(file, &:read) }
        RUBY

        assert_equal decompressed.split("\n"), run_script(script)
      end
    end

    describe "data that holds nothing" do
      it "raises Corrupt for empty data, which is not bzip2, as `bzip2 -d` does" do
        error = assert_raises(IOStreams::Errors::Corrupt) { IOStreams::Bzip2::Reader.stream(StringIO.new(""), &:read) }

        assert_instance_of IOStreams::Errors::StreamFailure, error
        assert_equal "The bzip2 data is empty", error.message
      end

      it "reads bzip2 data of an empty file as empty" do
        output = StringIO.new(+"".b)
        IOStreams::Bzip2::Writer.stream(output) { |io| io.write("") }

        assert_equal "", IOStreams::Bzip2::Reader.stream(StringIO.new(output.string), &:read)
      end

      it "still closes the input stream when autoclose is true" do
        input = StringIO.new(File.binread(file_name))
        IOStreams::Bzip2::Reader.stream(input, autoclose: true, &:read)

        assert_predicate input, :closed?
      end
    end
  end
end
