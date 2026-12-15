# frozen_string_literal: true

require_relative "test_helper"
require "timeout"

class WriterTest < Minitest::Test
  # A writer that only writes files, which records the name of each file that it writes.
  class FileOnlyWriter < IOStreams::Writer
    class << self
      attr_accessor :file_names
    end

    def self.file(file_name, &)
      file_names << file_name
      ::File.open(file_name, "wb", &)
    end
  end

  # The writer of a format that another gem could supply, which finishes or abandons its output with
  # `.finish_or_abort`: it writes "<" before the data that the block writes, then ">" once it finishes the output, or
  # "!" when it abandons it, unless `mark_abort` is false, when it passes no `abort:`.
  class FramedWriter < IOStreams::Writer
    def self.option_names
      %i[mark_abort]
    end

    def self.stream(output_stream, mark_abort: true)
      output_stream.write("<")
      finish = -> { output_stream.write(">") }
      abort  = -> { output_stream.write("!") } if mark_abort
      finish_or_abort(finish: finish, abort: abort) do
        yield(output_stream)
      end
    end
  end

  # A writer that calls `.finish_or_abort` on itself with the arguments that it is given, as a subclass does.
  class CallingWriter < IOStreams::Writer
    def self.call_finish_or_abort(...)
      finish_or_abort(...)
    end
  end

  describe IOStreams::Writer do
    let(:dir) { Dir.mktmpdir("iostreams_writer") }
    let(:file_name) { File.join(dir, "data.csv") }
    let(:data) { "name,age\njack,21\n" }

    before do
      FileOnlyWriter.file_names = []
    end

    after do
      FileUtils.rm_rf(dir)
    end

    describe ".stream" do
      it "writes to a temp file, rather than an empty local file by its name, copying it once the writer completes" do
        File.open(file_name, "wb") do |file|
          FileOnlyWriter.stream(file) { |io| io.write(data) }

          assert_equal data.size, file.pos
          file.write("jill,20\n")
        end

        assert_equal "#{data}jill,20\n", File.read(file_name)
        refute_includes FileOnlyWriter.file_names, file_name
      end

      it "leaves a local file untouched when the block raises" do
        File.open(file_name, "wb") do |file|
          assert_raises(ArgumentError) do
            FileOnlyWriter.stream(file) do |io|
              io.write(data)
              raise(ArgumentError, "from the block")
            end
          end
        end

        assert_equal "", File.read(file_name)
      end

      it "copies what was written when the block leaves early" do
        output = StringIO.new(+"")
        FileOnlyWriter.stream(output) do |io|
          io.write(data)
          break
        end

        assert_equal data, output.string
      end

      it "copies nothing when the thread writing it is killed" do
        output  = StringIO.new(+"")
        started = Queue.new
        thread  = Thread.new do
          FileOnlyWriter.stream(output) do |io|
            io.write(data)
            io.flush
            started << true
            sleep
          end
        end
        started.pop
        thread.kill.join

        assert_equal "", output.string
      end

      it "copies what an ensure block writes as its thread is killed, since it was written to its end" do
        output  = StringIO.new(+"")
        started = Queue.new
        thread  = Thread.new do
          started << true
          sleep
        ensure
          FileOnlyWriter.stream(output) { |io| io.write(data) }
        end
        started.pop
        thread.kill.join

        assert_equal data, output.string
      end

      it "returns the result of the block" do
        result = File.open(file_name, "wb") { |file| FileOnlyWriter.stream(file) { |io| io.write(data) } }

        assert_equal data.size, result
      end

      it "copies a temp file to a stream that is not a local file, and deletes it afterwards" do
        output = StringIO.new(+"")
        FileOnlyWriter.stream(output) { |io| io.write(data) }

        assert_equal data, output.string
        refute_path_exists FileOnlyWriter.file_names.first
      end

      it "copies a temp file to a local file that already has data, rather than replacing it" do
        File.write(file_name, "header\n")
        File.open(file_name, "ab") { |file| FileOnlyWriter.stream(file) { |io| io.write(data) } }

        assert_equal "header\n#{data}", File.read(file_name)
        refute_equal file_name, FileOnlyWriter.file_names.first
      end

      it "raises for a local file that was not opened for writing, rather than writing it by its name" do
        File.write(file_name, "")
        assert_raises(IOError) do
          File.open(file_name, "rb") { |file| FileOnlyWriter.stream(file) { |io| io.write(data) } }
        end

        assert_equal "", File.read(file_name)
        refute_includes FileOnlyWriter.file_names, file_name
      end
    end

    describe ".finish_or_abort" do
      let(:output) { StringIO.new(+"") }

      # An object whose #call needs an argument.
      let :needing_argument do
        callable = Object.new
        def callable.call(_io) = nil
        callable
      end

      # Writes "data" through the framed writer, returning from this method within the block.
      def write_and_return(output)
        FramedWriter.stream(output) do |io|
          io.write("data")
          return :returned
        end
        :not_returned
      end

      it "finishes the output when the block returns" do
        FramedWriter.stream(output) { |io| io.write("data") }

        assert_equal "<data>", output.string
      end

      it "returns the result of the block" do
        result = FramedWriter.stream(output) do |io|
          io.write("data")
          :result
        end

        assert_equal :result, result
      end

      it "finishes the output when the block leaves early with break" do
        result = FramedWriter.stream(output) do |io|
          io.write("data")
          break :broke
        end

        assert_equal :broke, result
        assert_equal "<data>", output.string
      end

      it "finishes the output when the block returns from the method that it is in" do
        assert_equal :returned, write_and_return(output)
        assert_equal "<data>", output.string
      end

      it "finishes the output when the block throws" do
        result = catch(:done) do
          FramedWriter.stream(output) do |io|
            io.write("data")
            throw :done, :thrown
          end
        end

        assert_equal :thrown, result
        assert_equal "<data>", output.string
      end

      it "abandons the output when the block raises" do
        error = assert_raises(ArgumentError) do
          FramedWriter.stream(output) do |io|
            io.write("data")
            raise(ArgumentError, "from the block")
          end
        end

        assert_equal "from the block", error.message
        assert_equal "<data!", output.string
      end

      it "abandons the output when the block raises an exception that is not a StandardError" do
        assert_raises(Interrupt) do
          FramedWriter.stream(output) do |io|
            io.write("data")
            raise(Interrupt)
          end
        end

        assert_equal "<data!", output.string
      end

      it "abandons the output when the block takes too long for Timeout" do
        assert_raises(Timeout::Error) do
          Timeout.timeout(0.05) do
            FramedWriter.stream(output) do |io|
              io.write("data")
              sleep
            end
          end
        end

        assert_equal "<data!", output.string
      end

      it "abandons the output when the thread writing it is killed" do
        started = Queue.new
        thread  = Thread.new do
          FramedWriter.stream(output) do |io|
            io.write("data")
            started << true
            sleep
          end
        end
        started.pop
        thread.kill.join

        assert_equal "<data!", output.string
      end

      it "abandons the output when the block kills its own thread" do
        Thread.new do
          FramedWriter.stream(output) do |io|
            io.write("data")
            Thread.current.kill
          end
        end.join

        assert_equal "<data!", output.string
      end

      it "finishes the output that an ensure block writes as its thread is killed, since it was written to its end" do
        started = Queue.new
        thread  = Thread.new do
          started << true
          sleep
        ensure
          FramedWriter.stream(output) { |io| io.write("data") }
        end
        started.pop
        thread.kill.join

        assert_equal "<data>", output.string
      end

      it "calls nothing when the block raises and no abort is given" do
        assert_raises(ArgumentError) do
          FramedWriter.stream(output, mark_abort: false) do |io|
            io.write("data")
            raise(ArgumentError, "from the block")
          end
        end

        assert_equal "<data", output.string
      end

      it "finishes the output when no abort is given" do
        FramedWriter.stream(output, mark_abort: false) { |io| io.write("data") }

        assert_equal "<data>", output.string
      end

      it "raises the exception of finish, without calling abort" do
        error = assert_raises(IOError) do
          CallingWriter.call_finish_or_abort(finish: -> { raise(IOError, "finish") }, abort: -> { flunk("aborted") }) do
            :written
          end
        end

        assert_equal "finish", error.message
      end

      it "takes a callable that is not a Proc, such as a Method" do
        events = []
        CallingWriter.call_finish_or_abort(finish: events.method(:clear)) do
          events << :written
        end

        assert_empty events
      end

      it "raises ArgumentError for an unknown keyword, without running the block" do
        error = assert_raises(ArgumentError) do
          CallingWriter.call_finish_or_abort(finish: -> {}, discard: -> {}) { flunk("ran the block") }
        end

        assert_match(/discard/, error.message)
      end

      it "raises ArgumentError without finish, without running the block" do
        error = assert_raises(ArgumentError) do
          CallingWriter.call_finish_or_abort(abort: -> {}) { flunk("ran the block") }
        end

        assert_match(/finish/, error.message)
      end

      it "raises ArgumentError for a finish that cannot be called, without running the block" do
        error = assert_raises(ArgumentError) do
          CallingWriter.call_finish_or_abort(finish: :finish) { flunk("ran the block") }
        end

        assert_equal "finish: must respond to #call with no arguments: :finish", error.message
      end

      it "raises ArgumentError for a finish that needs an argument, without running the block" do
        finish = ->(_io) {}
        error  = assert_raises(ArgumentError) do
          CallingWriter.call_finish_or_abort(finish: finish) { flunk("ran the block") }
        end

        assert_equal "finish: must respond to #call with no arguments: #{finish.inspect}", error.message
      end

      it "raises ArgumentError for an abort that cannot be called, without running the block" do
        error = assert_raises(ArgumentError) do
          CallingWriter.call_finish_or_abort(finish: -> {}, abort: "abort") { flunk("ran the block") }
        end

        assert_equal 'abort: must be nil or respond to #call with no arguments: "abort"', error.message
      end

      it "raises ArgumentError for an abort that needs an argument or a keyword, without running the block" do
        [needing_argument.method(:call), ->(error:) { error }].each do |abort|
          error = assert_raises(ArgumentError) do
            CallingWriter.call_finish_or_abort(finish: -> {}, abort: abort) { flunk("ran the block") }
          end

          assert_equal "abort: must be nil or respond to #call with no arguments: #{abort.inspect}", error.message
        end
      end

      it "raises ArgumentError for an object whose #call needs an argument, without running the block" do
        assert_raises(ArgumentError) do
          CallingWriter.call_finish_or_abort(finish: needing_argument) { flunk("ran the block") }
        end
      end

      it "takes a callable whose #method is its own" do
        callable = Struct.new(:method) do # rubocop:disable Lint/StructNewOverride -- a #method that is not Kernel's
          def call = nil
        end

        assert_equal :written, CallingWriter.call_finish_or_abort(finish: callable.new("GET")) { :written }
      end

      it "takes a callable whose #call cannot be found, such as a mock, which answers it with method_missing" do
        mock = Minitest::Mock.new
        mock.expect(:call, nil)

        assert_equal :written, CallingWriter.call_finish_or_abort(finish: mock) { :written }
        mock.verify
      end

      it "takes a callable whose arguments are optional, or a Proc, which ignores those that it is not given" do
        taking_any = Object.new
        def taking_any.call(*) = nil

        [proc { |_io| }, ->(_io = nil) {}, ->(**) {}, taking_any, taking_any.method(:call)].each do |callable|
          assert_equal :written, CallingWriter.call_finish_or_abort(finish: callable, abort: callable) { :written }
        end
      end

      it "raises ArgumentError without a block" do
        error = assert_raises(ArgumentError) { CallingWriter.call_finish_or_abort(finish: -> {}) }

        assert_equal "WriterTest::CallingWriter.finish_or_abort needs a block that writes the output", error.message
      end

      it "is a private class method, which a writer calls on itself" do
        assert_raises(NoMethodError) { IOStreams::Writer.finish_or_abort(finish: -> {}) { nil } }
        refute_respond_to FramedWriter, :finish_or_abort
      end

      describe "the writer of a format registered with IOStreams.register_extension" do
        let(:path) { IOStreams.path(dir, "data.txt.framed") }

        before do
          IOStreams.register_extension(:framed, nil, FramedWriter)
        end

        after do
          IOStreams.deregister_extension(:framed)
        end

        it "keeps a finished file when the block leaves early" do
          path.writer do |io|
            io.write("data")
            break
          end

          assert_equal "<data>", File.read(path.to_s)
        end

        it "removes the file when the block raises" do
          assert_raises(ArgumentError) do
            path.writer do |io|
              io.write("data")
              raise(ArgumentError, "from the block")
            end
          end

          refute_path_exists path.to_s
        end

        it "removes the file when the thread writing it is killed" do
          Thread.new do
            path.writer do |io|
              io.write("data")
              Thread.current.kill
            end
          end.join

          refute_path_exists path.to_s
        end

        it "abandons the output of an IO when the block raises" do
          assert_raises(ArgumentError) do
            IOStreams.stream(output).stream(:framed).writer do |io|
              io.write("data")
              raise(ArgumentError, "from the block")
            end
          end

          assert_equal "<data!", output.string
        end
      end
    end
  end
end
