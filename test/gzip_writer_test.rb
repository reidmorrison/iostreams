# frozen_string_literal: true

require_relative "test_helper"

class GzipWriterTest < Minitest::Test
  describe IOStreams::Gzip::Writer do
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
          IOStreams::Gzip::Writer.file(file_name) do |io|
            io.write(decompressed)
            53_534
          end

        assert_equal 53_534, result

        result = Zlib::GzipReader.open(file_name, &:read)
        temp_file.delete

        assert_equal decompressed, result
      end

      it "stream" do
        io_string = StringIO.new("".b)
        result    =
          IOStreams::Gzip::Writer.stream(io_string) do |io|
            io.write(decompressed)
            53_534
          end

        assert_equal 53_534, result

        io   = StringIO.new(io_string.string)
        gz   = Zlib::GzipReader.new(io)
        data = gz.read
        gz.close

        assert_equal decompressed, data
      end
    end

    describe "the stream supplied to a writer block" do
      it "answers the path of the file, as Zlib::GzipWriter does for an output stream with one" do
        Dir.mktmpdir do |dir|
          name = File.join(dir, "a.csv.gz")

          assert_equal name, IOStreams.path(name).writer(&:path)
        end
      end

      it "answers no path for an output stream without one, as Zlib::GzipWriter does" do
        IOStreams.stream(StringIO.new(+"".b)).stream(:gz).writer do |io|
          refute_respond_to io, :path
        end
      end

      # Each of #close and #finish ends the gzip data at once, as `Zlib::GzipWriter#close` and `#finish` do, and flushes
      # it to the output stream, which it leaves open, since it belongs to the caller.
      {close: nil, finish: IOStreams::Gzip::Writer::Output}.each_pair do |method, returned|
        describe "##{method}" do
          it "ends the gzip data at once, keeping the file of a path complete" do
            Dir.mktmpdir do |dir|
              file_name = File.join(dir, "people.csv.gz")
              result    = IOStreams.path(file_name).writer do |io|
                io.write("id,name\n")
                io.public_send(method)

                assert_predicate io, :closed?
                # Flushed to the file, as `IO#close` flushes what it holds.
                assert_equal "id,name\n", Zlib.gunzip(File.binread(file_name))
                io.public_send(method)
                :done
              end

              assert_equal :done, result
              assert_equal "id,name\n", IOStreams.path(file_name).read
            end
          end

          it "leaves the output stream open, and writes nothing more once the block returns" do
            output = StringIO.new(+"".b)
            ended  = nil
            IOStreams.stream(output).stream(:gz).writer do |io|
              io.write("a")
              io.public_send(method)
              ended = output.string.dup
            end

            refute_predicate output, :closed?
            assert_equal ended, output.string
            assert_equal "a", Zlib.gunzip(output.string)
          end

          if returned
            # As the gem's does, and IOStreams 3.0 did, so that code that asks it what an IO answers keeps working.
            it "returns the output stream, each time" do
              Dir.mktmpdir do |dir|
                IOStreams.path(File.join(dir, "people.csv.gz")).writer do |io|
                  io.write("id,name\n")
                  output = io.public_send(method)

                  assert_instance_of returned, output
                  assert_kind_of Integer, output.fileno
                  assert_same output, io.public_send(method)
                end
              end
            end
          else
            it "returns nil, as IO#close does" do
              IOStreams.stream(StringIO.new(+"".b)).stream(:gz).writer do |io|
                assert_nil io.public_send(method)
                assert_nil io.public_send(method)
              end
            end
          end
        end
      end

      # Like `Zlib::GzipWriter#to_io`, it returns the output stream, where what the application writes is not compressed.
      it "returns the output stream from the deprecated #to_io" do
        Dir.mktmpdir do |dir|
          file_name = File.join(dir, "people.csv.gz")
          IOStreams.path(file_name).writer do |io|
            io.write("id,name\n")

            assert_respond_to io, :to_io
            output = assert_deprecated(/gzip_writer_test.rb:\d+: warning: IOStreams: #to_io of a stream that compresses with gzip is deprecated/) { io.to_io }
            assert_instance_of IOStreams::Gzip::Writer::Output, output
            assert_kind_of Integer, output.fileno
            io.write("1,Jack\n")
          end

          assert_equal "id,name\n1,Jack\n", IOStreams.path(file_name).read
        end
      end

      # test/stream_io_test.rb checks that the stream flushes before anything is written, and twice in a row, for every
      # stream.
      describe "#flush" do
        # An output stream that counts its flushes, and raises the supplied exceptions from #write and #flush, if any.
        let :output do
          Class.new(StringIO) do
            attr_reader :flushes
            attr_accessor :write_failure, :flush_failure

            def write(*)
              raise(write_failure) if write_failure

              super
            end

            def flush
              @flushes = (@flushes || 0) + 1
              raise(flush_failure) if flush_failure

              self
            end
          end.new(+"".b)
        end

        it "flushes the output stream each time, also with nothing new to flush" do
          IOStreams.stream(output).stream(:gz).writer do |io|
            io.write("a")
            io.flush
            io.flush
            io.flush(Zlib::FULL_FLUSH)
            io.flush
          end

          assert_equal 4, output.flushes
          assert_equal "a", Zlib.gunzip(output.string)
        end

        # Which on JRuby `Zlib::GzipWriter#flush` does not, leaving what it flushes in the buffer of the File.
        it "flushes what was written so far to the file of a path" do
          Dir.mktmpdir do |dir|
            file_name = File.join(dir, "people.csv.gz")
            IOStreams.path(file_name).writer do |io|
              io.write("id,name\n")
              io.flush

              # The gzip data so far, without its trailer.
              assert_equal "id,name\n", Zlib::Inflate.new(Zlib::MAX_WBITS + 32).inflate(File.binread(file_name))
              io.write("1,Jack\n")
            end

            assert_equal "id,name\n1,Jack\n", Zlib.gunzip(File.binread(file_name))
          end
        end

        it "flushes in sync mode, which flushes after each write" do
          IOStreams.stream(output).stream(:gz).writer do |io|
            io.sync = true
            io.flush
            io.write("a")
            io.flush
            io.flush
          end

          assert_equal "a", Zlib.gunzip(output.string)
        end

        # It is not taken for one that the gzip stream raises when it has nothing new to flush.
        it "raises Zlib::BufError that the output stream raises from its #flush" do
          IOStreams.stream(output).stream(:gz).writer do |io|
            io.write("a")
            output.flush_failure = Zlib::BufError.new("the output stream")
            error                = assert_raises(Zlib::BufError) { io.flush }

            assert_equal "the output stream", error.message
            assert_equal 1, output.flushes
            output.flush_failure = nil
          end
        end

        # Rather than lose what the gem had to write, the gzip header.
        it "raises Zlib::BufError that the output stream raises from its #write, before anything is written" do
          IOStreams.stream(output).stream(:gz).writer do |io|
            output.write_failure = Zlib::BufError.new("the output stream")
            error                = assert_raises(Zlib::BufError) { io.flush }

            assert_equal "the output stream", error.message
            output.write_failure = nil
          end
        end

        # Rather than lose what the gem had to write, what it flushes.
        it "raises Zlib::BufError that the output stream raises from its #write, after a write" do
          IOStreams.stream(output).stream(:gz).writer do |io|
            io.write("a")
            output.write_failure = Zlib::BufError.new("the output stream")
            error                = assert_raises(Zlib::BufError) { io.flush }

            assert_equal "the output stream", error.message
            output.write_failure = nil
          end
        end
      end

      # The gzip data is not complete once #close failed to end it, such as for a full disk, so that the writer raises
      # once the block returns, even when the block rescued the failure, and a path keeps no file. On MRI the gem raises
      # `Zlib::GzipFile::Error` for every request then, as IOStreams 3.0 did; on JRuby the stream raises IOError, since
      # the gem would end the data again, writing the rest of it after what the output stream failed to write.
      describe "once #close failed" do
        let :failed_error do
          defined?(JRuby) ? IOError : Zlib::GzipFile::Error
        end

        let :failed_message do
          defined?(JRuby) ? "The gzip data is not complete, since ending it with #close failed" : "closed gzip stream"
        end

        # An output stream that raises Errno::ENOSPC from #write while `failing`, as a full disk does.
        let :output do
          Class.new(StringIO) do
            attr_accessor :failing

            def write(*)
              raise(Errno::ENOSPC) if failing

              super
            end
          end.new(+"".b)
        end

        # More than the gem holds back, so that it has written some of the gzip data before #close.
        let :data do
          Random.new(42).bytes(200_000)
        end

        it "raises once the block returns, though the block rescued the failure, writing nothing more" do
          written = nil
          error   = assert_raises(failed_error) do
            IOStreams.stream(output).stream(:gz).writer do |io|
              io.write(data)
              output.failing = true
              assert_raises(Errno::ENOSPC) { io.close }
              output.failing = false
              written = output.string.dup
            end
          end

          assert_equal failed_message, error.message
          assert_equal written, output.string
        end

        it "takes no more, writing nothing more" do
          assert_raises(failed_error) do
            IOStreams.stream(output).stream(:gz).writer do |io|
              io.write(data)
              output.failing = true
              assert_raises(Errno::ENOSPC) { io.close }
              output.failing = false
              written = output.string.dup

              refute_predicate io, :closed?
              requests = [-> { io.write("a") }, -> { io.puts("a") }, -> { io.putc("a") }, -> { io.flush }, -> { io.close },
                          -> { io.finish }]

              requests.each { |request| assert_equal failed_message, assert_raises(failed_error, &request).message }
              assert_equal written, output.string
            end
          end
        end

        it "keeps no file of a path" do
          Dir.mktmpdir do |dir|
            file_name = File.join(dir, "people.csv.gz")
            failing   = false
            open      = File.method(:open)
            # The file of the path raises Errno::ENOSPC from #write while `failing`.
            opener    = lambda do |*args, **options|
              open.call(*args, **options).tap do |file|
                file.define_singleton_method(:write) { |*objects| failing ? raise(Errno::ENOSPC) : super(*objects) }
              end
            end

            error = File.stub(:open, opener) do
              assert_raises(failed_error) do
                IOStreams.path(file_name).writer do |io|
                  io.write(data)
                  failing = true
                  assert_raises(Errno::ENOSPC) { io.close }
                  failing = false
                end
              end
            end

            assert_equal failed_message, error.message
            refute_path_exists file_name
          end
        end

        # Rather than the `Zlib::GzipFile::Error` that MRI's gem raises for ending the gzip data again once the block
        # raised, whose cause was the exception of the block, see `IOStreams::Gzip::Writer::Stream#abandon`.
        it "raises the exception of the block when the block does not rescue the failure, leaving the output stream open" do
          raised = nil
          error  = assert_raises(Errno::ENOSPC) do
            IOStreams.stream(output).stream(:gz).writer do |io|
              io.write(data)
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

        it "keeps no file of a path when the block does not rescue the failure" do
          Dir.mktmpdir do |dir|
            file_name = File.join(dir, "people.csv.gz")
            failing   = false
            open      = File.method(:open)
            # The file of the path raises Errno::ENOSPC from #write while `failing`.
            opener    = lambda do |*args, **options|
              open.call(*args, **options).tap do |file|
                file.define_singleton_method(:write) { |*objects| failing ? raise(Errno::ENOSPC) : super(*objects) }
              end
            end

            File.stub(:open, opener) do
              assert_raises(Errno::ENOSPC) do
                IOStreams.path(file_name).writer do |io|
                  io.write(data)
                  failing = true
                  io.close
                end
              end
            end

            refute_path_exists file_name
          end
        end
      end
    end

    describe ".check" do
      it "accepts the levels of zlib" do
        [nil, -1, 0, 9].each { |level| assert_nil IOStreams::Gzip::Writer.check(level: level) }
      end

      it "raises for a level that zlib cannot compress with" do
        [10, -2, "9", 1.5].each do |level|
          error = assert_raises(ArgumentError) { IOStreams::Gzip::Writer.check(level: level) }
          assert_equal "Invalid gzip level #{level.inspect}: supply an Integer from 0, no compression, to 9, the best " \
                       "compression, or -1 for the default", error.message
        end
      end

      it "raises from .stream too" do
        assert_raises(ArgumentError) { IOStreams::Gzip::Writer.stream(StringIO.new("".b), level: 10) { |io| io.write(decompressed) } }
      end

      it "keeps an existing local file" do
        File.write(file_name, "precious")

        assert_raises(ArgumentError) { IOStreams.path(file_name).stream(:gz, level: 10).write(decompressed) }
        assert_equal "precious", File.read(file_name)
      end
    end
  end
end
