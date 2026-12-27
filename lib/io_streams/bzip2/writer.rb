# frozen_string_literal: true

module IOStreams
  module Bzip2
    class Writer < IOStreams::Writer
      # The block sizes of libbz2, in units of 100k.
      BLOCK_SIZES = (1..9)

      # The work factors of libbz2, where 0 uses its default, 30.
      WORK_FACTORS = (0..250)

      def self.option_names
        %i[autoclose block_size work_factor]
      end

      # Raises ArgumentError for a block size or work factor that libbz2 cannot compress with, such as a block size of 10,
      # and LoadError when the `bzip2-ffi` gem is not installed, so that they raise before a path opens its output, which
      # would replace an existing file, see `IOStreams::StreamFormat#check_stream`. Any `autoclose` can be written with.
      def self.check(autoclose: false, block_size: nil, work_factor: nil) # rubocop:disable Lint/UnusedMethodArgument
        # Loads the gem unless its writer is defined, rather than its module, which its version file defines alone, or
        # each time, since `require` in another Ractor waits for the main one, see `Utils.load_soft_dependency`.
        Utils.load_soft_dependency("bzip2-ffi", "Bzip2", "bzip2/ffi") unless defined?(::Bzip2::FFI::Writer)

        unless block_size.nil? || (block_size.is_a?(Integer) && BLOCK_SIZES.cover?(block_size))
          raise(ArgumentError, "Invalid bzip2 block_size #{block_size.inspect}: supply an Integer from 1 (100k) to 9 (900k)")
        end
        return if work_factor.nil? || (work_factor.is_a?(Integer) && WORK_FACTORS.cover?(work_factor))

        raise(ArgumentError, "Invalid bzip2 work_factor #{work_factor.inspect}: supply an Integer from 0 to 250, where 0 " \
                             "uses the default of libbz2")
      end

      # Write to a stream, compressing with Bzip2
      #
      # Parameters are passed through to `Bzip2::FFI::Writer`:
      #   autoclose: [true|false]
      #     Close the output stream when the writer is closed.
      #     Default: false
      #
      #   block_size: [Integer]
      #     Compression block size, from 1 (100k) to 9 (900k).
      #     Default: 9
      #
      #   work_factor: [Integer]
      #     How much effort to spend on highly repetitive input before falling back
      #     to a slower algorithm, from 0 to 250. 0 uses the libbz2 default.
      #     Default: 0
      #
      # The stream supplied to the block responds to the methods of an IO that write, see `IOStreams::Writable`, and its
      # `#flush` and `#close` flush the output stream too, see Stream.
      #
      # The end of the bzip2 data is written when the block returns, including when it leaves early, such as with
      # `break`. It is not written when the block raises, or its thread is killed, so that the output does not look like
      # a complete file of the partial data, see `IOStreams::AbortableOutput`, unless the block closed the stream first,
      # which writes it at once, see `Stream#close`. When the block's `#close` failed, this method raises once the block
      # returns, even when the block rescued that failure, see `Stream#complete`.
      def self.stream(output_stream, autoclose: false, block_size: nil, work_factor: nil)
        check(autoclose: autoclose, block_size: block_size, work_factor: work_factor)

        output = AbortableOutput.new(output_stream)
        io     = ::Bzip2::FFI::Writer.new(output, autoclose: autoclose, block_size: block_size, work_factor: work_factor)
        stream = Stream.new(io, output)
        Utils.finish_or_abort(finish: -> { stream.__send__(:complete) }, abort: -> { stream.__send__(:abandon) }) do
          yield(stream)
        end
      end

      # The stream that the writer yields: the `Bzip2::FFI::Writer`, with the methods of an IO that write, see
      # `IOStreams::Writable::Adapter`, whose `#flush` and `#close` flush the output stream too, as `IO#flush` flushes
      # the IO, and `IO#close` flushes what it holds.
      class Stream < Writable::Adapter
        # Parameters
        #   bzip2_writer: [Bzip2::FFI::Writer]
        #     The writer that compresses.
        #
        #   output: [IOStreams::AbortableOutput]
        #     The output stream that the bzip2 writer writes to, which flushes the stream below it only when that has
        #     `#flush`.
        def initialize(bzip2_writer, output)
          super(bzip2_writer)
          @output = output
          @failed = false
        end

        # Like `Bzip2::FFI::Writer#flush`: writes what was written so far to the output stream, compressed, ending the
        # block of bzip2 in progress. And flushes the output stream, which the gem does not, so that what was flushed
        # could stay in the buffer of a File. Returns self, as `IO#flush` returns the IO, rather than the gem's writer.
        def flush
          __getobj__.flush
          @output.flush
          self
        end

        # Like `Bzip2::FFI::Writer#close`: ends the bzip2 data at once, so that the output holds a complete file of what
        # was written, even when the block then raises, after which nothing more can be written, and a write raises
        # IOError, as the gem's does. And flushes the output stream, as `IO#close` flushes what it holds, which the gem
        # does not, so that what was written could stay in the buffer of a File, unless the gem closed it, with
        # `autoclose: true`, which flushes it. Returns nil, as `IO#close` does, and does nothing once the stream is
        # closed, as `IO#close` does, rather than raise IOError, as the gem does. The writer ends the bzip2 data itself
        # once the block returns, so the block need not close the stream.
        #
        # When ending the data raises, such as when the output stream fails, the data is not complete, so the writer
        # raises once the block returns, even when the block rescued the failure, as does #close, see #check_failure. A
        # write or flush then raises the `Bzip2::FFI::Error::SequenceError` of the gem, which has begun to end the data.
        def close
          check_failure
          bzip2_writer = __getobj__
          return if bzip2_writer.closed?

          # The gem answers once it is open only.
          closes_output = bzip2_writer.autoclose?
          begin
            bzip2_writer.close
          rescue ::Exception # rubocop:disable Lint/RescueException -- whatever stops the end of the bzip2 data
            @failed = true
            raise
          end
          @output.flush unless closes_output
          nil
        end

        private

        # Ends the bzip2 data once the block of the writer returns, unless #close ended it, which also frees the memory of
        # libbz2, which the gem otherwise only frees once its writer is garbage collected. Raises when #close failed to
        # end it, even when the block rescued that failure, so that the output is not kept as a complete file, see
        # #check_failure and `IOStreams::Utils.finish_or_abort`.
        def complete
          check_failure
          end_data
        end

        # Discards what is written from now on, see `IOStreams::AbortableOutput`, and ends the bzip2 data, unless #close
        # ended it, so that the gem frees the memory of libbz2, once the block raises, or its thread is killed, since what
        # was written is not complete, so that the output does not look like a complete file of it.
        #
        # Nor once #close failed to end it, see #close, so that the exception of the block, such as the `Errno::ENOSPC`
        # of that #close, is raised, rather than what the gem raises when it cannot end the data again, see
        # #check_failure, such as its `Bzip2::FFI::Error::SequenceError`. The gem then frees the memory of libbz2 once
        # its writer is garbage collected.
        def abandon
          @output.discard
          end_data unless @failed
        end

        # Raises once #close failed to end the bzip2 data, see #close, so that the writer does not keep the output as a
        # complete file, see #complete. The gem raises nothing then, but ends the data again as though nothing had failed,
        # writing the rest of it after the part that the output stream failed to write, which damages the file. So what
        # it writes from now on is discarded, as #abandon discards it, and the data is ended where it is discarded, which
        # frees the memory of libbz2. The gem raises then when it cannot end the data again, as it did before IOStreams
        # 3.1, such as its `Bzip2::FFI::Error::SequenceError` when it had ended the data before the output stream failed,
        # or its `Bzip2::FFI::Error::ParamError` when it had freed libbz2 before the output stream failed to close, with
        # `autoclose: true`. Otherwise this method raises IOError.
        def check_failure
          return unless @failed

          @output.discard
          end_data
          raise(::IOError, "The bzip2 data is not complete, since ending it with #close failed")
        end

        # Ends the bzip2 data, unless it has ended, which frees the memory of libbz2, see #complete.
        def end_data
          bzip2_writer = __getobj__
          bzip2_writer.close unless bzip2_writer.closed?
        end
      end
    end
  end
end
