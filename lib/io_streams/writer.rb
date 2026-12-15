# frozen_string_literal: true

module IOStreams
  class Writer
    # Returns [Array<Symbol>] the names of the arguments that a stream supplies to this writer, rather than a caller, such as
    # `rows:` of a format that reads and writes rows itself, see `IOStreams::StreamFormat#rows_format`, which are not
    # options, so that a call cannot supply them. None by default.
    def self.argument_names
      []
    end

    # Returns [Array<Symbol>] the names of the options this writer accepts,
    # or [nil] when the writer does not declare them.
    #
    # When declared, only these options are passed to the writer.
    def self.option_names
      nil
    end

    # Returns [Array<Symbol>] the options of the reader of its format that this writer does not support, so that
    # `IOStreams::StreamFormat#validate_options` raises for them when writing, with a message that names the
    # direction that they belong to, rather than ignoring them.
    #
    # One option hash is shared by the reader and the writer for a stream, so that the same path can be
    # written and then read. So by default the reader's options are also valid when writing, and are
    # ignored, since only `option_names` are passed to the writer. List an option of the reader here when a
    # caller could expect it to have an effect when writing, such as an option that chooses what to read, which
    # must raise until the writer supports it.
    def self.unsupported_option_names
      []
    end

    # Returns [Array<Symbol>] the names of the options whose values must not be displayed, such as a passphrase,
    # so that `#inspect` on a path or stream does not display them, see `IOStreams::StreamFormat#redact_options`.
    def self.sensitive_option_names
      []
    end

    # Yields, then finishes the output by calling `finish`, such as to write the end of the compressed data without
    # closing the output stream, once the block returns, including when it leaves early, such as with `break`, `return`
    # or `throw`, which keeps what was written so far. Calls `abort` instead, when given, such as to discard what was
    # written, when the block raises any exception, including one that is not a `StandardError`, such as `Interrupt`
    # or the one that `Timeout.timeout` raises, or when its thread is killed while it runs, which raises nothing, since
    # then what was written is not complete. Only one of them is called, once.
    #
    # A thread that was already being killed when the block began, such as one whose `ensure` block writes a file as it
    # stops, cannot be killed again, so its block runs to its end, and the output is finished.
    #
    # A writer calls it on itself within its `.stream`, around the `yield` of the stream that the block writes, so
    # that a path keeps a complete file when the block leaves early, and removes the file when the block fails:
    #
    #   def self.stream(output_stream, level: 6)
    #     compressor = MyXzLibrary::Compressor.new(output_stream, level: level)
    #     finish_or_abort(finish: -> { compressor.finish }) do
    #       yield(compressor)
    #     end
    #   end
    #
    # Parameters:
    #   finish: [Proc]
    #     Called with no arguments once the block returns. An exception that it raises is raised to the caller, and
    #     `abort` is not called.
    #   abort: [Proc]
    #     Called with no arguments, instead of `finish`, when the block raises, or its thread is killed. An exception
    #     that it raises replaces the one that the block raised, so keep it from raising.
    #     Default: nil, nothing is called.
    #
    # Returns the result of the block.
    #
    # Raises ArgumentError before the block runs when `finish` or `abort` does not respond to `#call`, or requires an
    # argument or a keyword, as its `#parameters` say, such as a lambda `->(io) { ... }`, or there is no block, rather
    # than when the output would be finished or discarded.
    #
    # It is a private class method, which a writer calls on itself, since the writer knows how to finish or discard its
    # own output, while when to do which is the rule of IOStreams. It is not one that others call on a writer, and a
    # private method can be made public later, while a public one stays public. The writers of formats of other gems
    # call it, as docs/extending.md shows, so its keywords and what they mean stay backward compatible.
    def self.finish_or_abort(finish:, abort: nil, &block)
      raise(ArgumentError, "#{self}.finish_or_abort needs a block that writes the output") unless block
      unless Utils.callable_without_arguments?(finish)
        raise(ArgumentError, "finish: must respond to #call with no arguments: #{finish.inspect}")
      end
      unless abort.nil? || Utils.callable_without_arguments?(abort)
        raise(ArgumentError, "abort: must be nil or respond to #call with no arguments: #{abort.inspect}")
      end

      Utils.finish_or_abort(finish: finish, abort: abort, &block)
    end
    private_class_method :finish_or_abort

    # When a Writer does not support streams, it writes to a local temp file, which is then copied to the stream
    # once the writer has completed, so that the stream never holds partial output when the writer fails.
    #
    # The file is copied when the block returns, including when it leaves early, such as with `break`, which keeps
    # what was written so far, as a writer that supports streams does. It is not copied when the block raises, or its
    # thread is killed.
    def self.stream(output_stream, **args, &block)
      purpose = "the output of #{self}, which only writes files"
      Utils.private_temp_file("iostreams_writer", purpose: purpose) do |file_name|
        copy = -> { ::File.open(file_name, "rb") { |source| ::IO.copy_stream(source, output_stream) } }
        Utils.finish_or_abort(finish: copy) { file(file_name, **args, &block) }
      end
    end

    # When a Writer supports streams, also allow it to simply support a file
    def self.file(file_name, **args, &block)
      ::File.open(file_name, "wb") { |file| stream(file, **args, &block) }
    end

    # For processing by either a file name or an open IO stream.
    def self.open(file_name_or_io, **args, &)
      file_name_or_io.is_a?(String) ? file(file_name_or_io, **args, &) : stream(file_name_or_io, **args, &)
    end

    attr_reader :output_stream

    def initialize(output_stream)
      @output_stream = output_stream
    end
  end
end
