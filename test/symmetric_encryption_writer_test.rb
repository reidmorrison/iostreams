# frozen_string_literal: true

require_relative "test_helper"

class SymmetricEncryptionWriterTest < Minitest::Test
  describe IOStreams::SymmetricEncryption::Writer do
    # What symmetric-encryption raises for the version of a cipher that is not configured: version 5 raises its
    # UnknownVersionError, and deprecates CipherError, which version 4 raises, so that naming it would report a warning.
    let :unknown_version_error do
      if ::SymmetricEncryption.const_defined?(:UnknownVersionError, false)
        ::SymmetricEncryption::UnknownVersionError
      else
        ::SymmetricEncryption::CipherError
      end
    end

    let :decrypted do
      File.read(File.join(File.dirname(__FILE__), "files", "text.txt"))
    end

    describe ".stream" do
      it "writes an encrypted stream" do
        io_string = StringIO.new("".b)
        IOStreams::SymmetricEncryption::Writer.stream(io_string) do |io|
          io.write(decrypted)
        end

        refute_equal decrypted, io_string.string
        io = StringIO.new(io_string.string)

        assert_equal decrypted, ::SymmetricEncryption::Reader.open(io, &:read)
        assert_equal [true, true], header_and_compression(io_string.string)
      end

      it "raises for an option that it does not take" do
        error = assert_raises(ArgumentError) { IOStreams::SymmetricEncryption::Writer.stream(StringIO.new, bogus: 1) { |io| io.write(decrypted) } }
        assert_equal "unknown keyword: :bogus", error.message
      end

      it "writes an uncompressed encrypted stream" do
        io_string = StringIO.new("".b)
        IOStreams::SymmetricEncryption::Writer.stream(io_string, compress: false) do |io|
          io.write(decrypted)
        end

        io = StringIO.new(io_string.string)

        assert_equal decrypted, ::SymmetricEncryption::Reader.open(io, &:read)
        assert_equal [true, false], header_and_compression(io_string.string)
      end

      # Returns [Array<true|false>] whether the encrypted data has a header, and whether the header says that the data
      # is compressed.
      def header_and_compression(encrypted)
        reader = ::SymmetricEncryption::Reader.new(StringIO.new(encrypted))
        [reader.header_present?, reader.compressed?]
      end
    end

    describe ".enc extension" do
      let :path do
        IOStreams.join("symmetric_encryption_writer_test.enc")
      end

      after do
        path.delete
      end

      it "encrypts when writing to a path with a .enc extension" do
        path.write(decrypted)

        refute_equal decrypted, IOStreams.path(path.to_s).raw.read
        assert_equal decrypted, IOStreams.path(path.to_s).read
      end
    end

    # The data is compressed by the gzip stream, see test/gzip_writer_test.rb, which the block writes to.
    describe "the stream supplied to a writer block" do
      before do
        skip("symmetric-encryption 5 writes .enc itself") if ::SymmetricEncryption.const_defined?(:IOStreams, false)
      end

      %i[close finish].each do |method|
        it "ends the compressed data, and returns nil, with ##{method}, keeping the file of a path complete" do
          Dir.mktmpdir do |dir|
            file_name = File.join(dir, "people.csv.enc")
            IOStreams.path(file_name).writer do |io|
              io.write("id,name\n")

              assert_nil io.public_send(method)
              assert_predicate io, :closed?
            end

            assert_equal "id,name\n", IOStreams.path(file_name).read
          end
        end

        it "leaves the output stream open, which the writer then ends, with ##{method}" do
          output = StringIO.new(+"".b)
          IOStreams.stream(output).stream(:enc).writer do |io|
            io.write("a")
            io.public_send(method)
          end

          refute_predicate output, :closed?
          assert_equal "a", ::SymmetricEncryption::Reader.open(StringIO.new(output.string), &:read)
        end
      end

      # Such as the stream of an S3 upload.
      it "closes within an output stream without #close" do
        output = Class.new do
          attr_reader :string

          def initialize
            @string = +"".b
          end

          def write(data)
            @string << data.b
            data.bytesize
          end
        end.new
        IOStreams.stream(output).stream(:enc).writer do |io|
          io.write("a")
          io.close
        end

        assert_equal "a", ::SymmetricEncryption::Reader.open(StringIO.new(output.string), &:read)
      end

      it "is not converted to an IO, since it is not one" do
        Dir.mktmpdir do |dir|
          file_name = File.join(dir, "people.csv.enc")
          IOStreams.path(file_name).writer do |io|
            io.write("id,name\n")

            refute_respond_to io, :to_io
            assert_raises(NoMethodError) { io.to_io }
            io.write("1,Jack\n")
          end

          assert_equal "id,name\n1,Jack\n", IOStreams.path(file_name).read
        end
      end
    end

    describe ".check" do
      it "accepts the options of the configured cipher" do
        assert_nil IOStreams::SymmetricEncryption::Writer.check
        assert_nil IOStreams::SymmetricEncryption::Writer.check(compress: false, header: false)
      end

      it "raises what the writer of the gem raises" do
        assert_raises(unknown_version_error) { IOStreams::SymmetricEncryption::Writer.check(version: 99) }
        assert_raises(ArgumentError) { IOStreams::SymmetricEncryption::Writer.check(random_iv: false) }
      end

      it "keeps an existing local file" do
        Dir.mktmpdir do |dir|
          file_name = File.join(dir, "data.csv.enc")
          File.write(file_name, "precious")

          assert_raises(unknown_version_error) { IOStreams.path(file_name).option(:enc, version: 99).write(decrypted) }
          assert_equal "precious", File.read(file_name)
        end
      end
    end
  end
end
