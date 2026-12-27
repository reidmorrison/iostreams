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

    # The data is compressed by the gzip stream, see test/gzip_writer_test.rb, unless `compress: false`.
    describe "the stream supplied to a writer block" do
      before do
        skip("symmetric-encryption 5 writes .enc itself") if ::SymmetricEncryption.const_defined?(:IOStreams, false)
      end

      # An output stream without #close, such as the stream of an S3 upload.
      let :output_without_close do
        Class.new do
          attr_reader :string

          def initialize
            @string = +"".b
          end

          def write(data)
            @string << data.b
            data.bytesize
          end
        end.new
      end

      # An output stream that counts its writes, and raises Errno::ENOSPC from the write numbered `failing_from` on, as a
      # full disk does.
      let :failing_output do
        Class.new(StringIO) do
          attr_accessor :failing_from
          attr_reader :writes

          def write(*)
            @writes = (@writes || 0) + 1
            raise(Errno::ENOSPC) if failing_from && @writes >= failing_from

            super
          end
        end
      end

      let :failed_message do
        "The .enc data is not complete, since ending it with #close failed"
      end

      def decrypt(encrypted)
        ::SymmetricEncryption::Reader.open(StringIO.new(encrypted), &:read)
      end

      {"compressed" => {}, "without compression" => {compress: false}}.each_pair do |label, options|
        describe label do
          it "ends the data at once with #close, which returns nil, keeping the file of a path complete" do
            Dir.mktmpdir do |dir|
              file_name = File.join(dir, "people.csv.enc")
              IOStreams.path(file_name).option(:enc, **options).writer do |io|
                io.write("id,name\n")

                assert_nil io.close
                assert_predicate io, :closed?
                # Flushed to the file, as `IO#close` flushes what it holds.
                assert_equal "id,name\n", decrypt(File.binread(file_name))
                assert_nil io.close
              end

              assert_equal "id,name\n", IOStreams.path(file_name).read
            end
          end

          it "leaves the output stream open with #close" do
            output = StringIO.new(+"".b)
            IOStreams.stream(output).stream(:enc, **options).writer do |io|
              io.write("a")
              io.close
            end

            refute_predicate output, :closed?
            assert_equal "a", decrypt(output.string)
          end

          it "raises for a write once closed, as an IO does, rather than write past the end of the data" do
            output = StringIO.new(+"".b)
            IOStreams.stream(output).stream(:enc, **options).writer do |io|
              io.write("a")
              io.close

              assert_raises(*(options.empty? ? [Zlib::GzipFile::Error, IOError] : [IOError])) { io.write("b") }
            end

            assert_equal "a", decrypt(output.string)
          end

          # Through the stream kept after the block, once the writer ended the data.
          it "raises for a write once the block has returned, rather than write past the end of the data" do
            output = StringIO.new(+"".b)
            kept   = IOStreams.stream(output).stream(:enc, **options).writer do |io|
              io.write("a")
              io
            end
            written = output.string.dup

            assert_raises(*(options.empty? ? [Zlib::GzipFile::Error, IOError] : [IOError])) { kept.write("b" * 100) }
            assert_equal written, output.string
            assert_equal "a", decrypt(output.string)
          end

          it "does nothing for #close once the data has ended, also once the caller has closed its output stream" do
            Dir.mktmpdir do |dir|
              file_name = File.join(dir, "people.csv.enc")
              File.open(file_name, "wb") do |output|
                IOStreams.stream(output).stream(:enc, **options).writer do |io|
                  io.write("a")

                  assert_nil io.close
                  output.close

                  assert_nil io.close
                end
              end

              assert_equal "a", decrypt(File.binread(file_name))
            end
          end

          # Through the stream kept after the block, once the writer ended the data and closed the file of the path.
          it "does nothing for #close once the block has returned" do
            Dir.mktmpdir do |dir|
              file_name = File.join(dir, "people.csv.enc")
              kept      = IOStreams.path(file_name).option(:enc, **options).writer do |io|
                io.write("a")
                io
              end

              assert_nil kept.close
              assert_equal "a", IOStreams.path(file_name).read
            end
          end

          it "closes within an output stream without #close" do
            IOStreams.stream(output_without_close).stream(:enc, **options).writer do |io|
              io.write("a")
              io.close
            end

            assert_equal "a", decrypt(output_without_close.string)
          end

          # `SymmetricEncryption::Writer#close(close_child_stream = true)` closes the output stream too, unless false.
          [true, false, nil].each do |close_child_stream|
            it "takes #{close_child_stream.inspect} for the argument of the gem's #close, leaving the output stream open" do
              output = StringIO.new(+"".b)
              IOStreams.stream(output).stream(:enc, **options).writer do |io|
                io.write("a")

                assert_nil io.close(close_child_stream)
                assert_predicate io, :closed?
              end

              refute_predicate output, :closed?
              assert_equal "a", decrypt(output.string)
            end
          end

          it "raises for any other argument of #close" do
            output = StringIO.new(+"".b)
            IOStreams.stream(output).stream(:enc, **options).writer do |io|
              io.write("a")
              error = assert_raises(ArgumentError) { io.close(1) }
              assert_equal "Invalid argument for #close of the stream of the .enc writer: 1, supply true or false, or none",
                           error.message
              refute_predicate io, :closed?
            end

            assert_equal "a", decrypt(output.string)
          end

          it "returns itself from #flush, as IO#flush returns the IO" do
            output = StringIO.new(+"".b)
            IOStreams.stream(output).stream(:enc, **options).writer do |io|
              io.write("a")

              assert_same io, io.flush
              io.flush.puts("b")
            end

            assert_equal "ab\n", decrypt(output.string)
          end

          # So that a path discards its file, see `IOStreams::Utils.finish_or_abort`, rather than keep one that cannot be
          # decrypted, since the gem's writer would end the data again with another last block. With compression, the
          # gzip data has ended, and test/gzip_writer_test.rb checks a failure to end it.
          it "raises once the block returns when writing the last block of the cipher failed, though the block rescued " \
             "it, and takes no more" do
            # The writes of the data, the last of which writes the last block of the cipher.
            counted = failing_output.new(+"".b)
            IOStreams.stream(counted).stream(:enc, **options).writer { |io| io.write("id,name\n") }

            output  = failing_output.new(+"".b)
            written = nil
            error   = assert_raises(IOError) do
              IOStreams.stream(output).stream(:enc, **options).writer do |io|
                io.write("id,name\n")
                output.failing_from = counted.writes
                assert_raises(Errno::ENOSPC) { io.close }
                output.failing_from = nil
                written = output.string.dup

                # With compression, the gzip stream raises for what is written, since the gzip data has ended, on MRI the
                # `Zlib::GzipFile::Error` of its gem.
                writes = options.empty? ? [Zlib::GzipFile::Error, IOError] : [IOError]

                [-> { io.write("a") }, -> { io.puts("a") }, -> { io.flush }].each { |request| assert_raises(*writes, &request) }
                assert_equal failed_message, assert_raises(IOError) { io.close }.message
                assert_equal written, output.string
              end
            end

            assert_equal failed_message, error.message
            assert_equal written, output.string
          end
        end
      end

      # As the gzip stream's, see test/gzip_writer_test.rb, ending only the compression, as IOStreams 3.0 did.
      it "returns the stream below the compression from #finish and the deprecated #to_io, when compressed" do
        Dir.mktmpdir do |dir|
          file_name = File.join(dir, "people.csv.enc")
          IOStreams.path(file_name).writer do |io|
            io.write("id,name\n")

            output = assert_deprecated(/symmetric_encryption_writer_test.rb:\d+: warning: IOStreams: #to_io of a stream that compresses with gzip is deprecated/) { io.to_io }
            assert_instance_of IOStreams::Gzip::Writer::Output, output
            assert_same output, io.finish
            assert_predicate io, :closed?
          end

          assert_equal "id,name\n", IOStreams.path(file_name).read
        end
      end

      it "answers no #finish or #to_io without compression, as the gem's writer does not" do
        IOStreams.stream(StringIO.new(+"".b)).stream(:enc, compress: false).writer do |io|
          refute_respond_to io, :finish
          refute_respond_to io, :to_io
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
