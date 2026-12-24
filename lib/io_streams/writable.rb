# frozen_string_literal: true

require "delegate"
require "stringio"

module IOStreams
  # The methods of an IO that write, `#write`, `#<<`, `#print`, `#puts`, `#printf` and `#putc`, for the stream that a
  # writer block writes to, that of a format or of a store, so that the code that writes the data works whichever format
  # the file name names, and whichever store holds the file, since a path is configuration, whose file name can change
  # from `.gz` to `.bz2`, and whose url from a local file to S3.
  #
  # The class that includes it supplies `#write_data`, which writes [String] data, and returns [Integer] the number of
  # bytes written. The writer of a gem that lacks these methods is wrapped in an Adapter.
  module Writable
    # The newline at the end of text in an encoding whose characters are each 2 or 4 bytes, UTF-16 and UTF-32, as
    # `IO#puts` finds it, big-endian for "UTF-16" and "UTF-32", as Ruby reads them, see #newline_at_end?.
    NEWLINES = {
      ::Encoding::UTF_16BE => "\x00\n", ::Encoding::UTF_16LE => "\n\x00", ::Encoding::UTF_16 => "\x00\n",
      ::Encoding::UTF_32BE => "\x00\x00\x00\n", ::Encoding::UTF_32LE => "\n\x00\x00\x00",
      ::Encoding::UTF_32 => "\x00\x00\x00\n"
    }.transform_values { |newline| newline.b.freeze }.freeze

    # Like `IO#write`: writes the text of each object, see #text_of, and returns [Integer] the number of bytes written.
    def write(*objects)
      objects.sum { |object| write_data(text_of(object)) }
    end

    # Returns self, so that writes can be chained, such as `io << "a" << "b"`.
    def <<(object)
      write(object)
      self
    end

    # Like `IO#print`: writes the text of each object, with the output field separator `$,` between them, and the output
    # record separator `$\` after them, when each one is set. Returns nil.
    #
    # Without any objects `IO#print` writes `$_`, the last line that its caller read, such as with `Kernel#gets`, which a
    # method written in Ruby cannot read, since it belongs to the method that read it, so only `$\` is written.
    def print(*objects)
      field_separator = $,
      if field_separator.nil?
        write(*objects)
      else
        objects.each_with_index do |object, index|
          write(field_separator) if index.positive?
          write(object)
        end
      end
      write($\) unless $\.nil?
      nil
    end

    # Like `IO#puts`: writes each object, and each element of an Array, followed by a newline unless it already ends
    # with one, or a newline without any objects. Returns nil.
    #
    # The text of each one keeps its encoding, as `IO#puts` writes it, which a writer of text, such as the encode stream,
    # converts, and a writer of bytes, such as gzip, writes as it is. Lines whose encodings Ruby combines without
    # changing their text, such as those of an Array of UTF-8 Strings, are written together, see #puts_line.
    def puts(*objects)
      if objects.empty?
        write("\n")
      else
        lines = puts_lines(objects, nil, nil)
        write(lines) if lines
      end
      nil
    end

    # Like `IO#printf`: writes the objects formatted with the format string. Returns nil.
    def printf(format, *objects)
      write(::Kernel.format(format, *objects))
      nil
    end

    # Like `IO#putc`: writes the first character of a String, in its encoding, which can be several bytes, such as "é"
    # in UTF-8, and nothing for an empty String, otherwise the byte of an Integer, or of an object that converts to one
    # with `#to_int`, such as a Float, modulo 256, see #putc_byte. Returns the object.
    #
    # Raises TypeError for any other object, as `IO#putc` does, also for one that converts to a String with `#to_str`,
    # and RangeError for an Integer that does not fit in 32 bits.
    #
    # Writes the whole character on every platform, as `IO#putc` does on MRI, and `StringIO#putc` does, while on JRuby
    # `IO#putc` of a File writes only its first byte, as `Zlib::GzipWriter#putc` does on every platform, which also
    # raises TypeError for an empty String.
    def putc(object)
      # The first character, as `IO#putc` takes it, rather than with the `#[]` of a String subclass.
      write(object.is_a?(::String) ? ::String.instance_method(:[]).bind_call(object, 0, 1) : putc_byte(object))
      object
    end

    private

    # Returns [String] the byte that `IO#putc` writes for an object that is not a String, raising as `IO#putc` raises,
    # see #putc, since a StringIO writes it.
    #
    # An ASCII character is US-ASCII text, so that a writer of text, such as the encode stream, converts it, as Ruby
    # converts it for an IO with an external encoding, such as "\n" to "\n\x00" in UTF-16LE, and any other byte is
    # binary data, which such a writer takes to be in the encoding that it writes, see `IOStreams::Encode::Writer`.
    def putc_byte(object)
      buffer = ::StringIO.new(+"".b)
      buffer.putc(object)
      byte = buffer.string
      byte.ascii_only? ? byte.force_encoding(::Encoding::US_ASCII) : byte
    end

    # Returns [String|nil] the supplied lines, which are still to be written, with the lines of the objects, as
    # `IO#puts` writes them: each element of an Array, "[...]" for an Array within itself, otherwise the text of the
    # object, see #text_of, each followed by a newline unless it already ends with one, see #puts_line.
    #
    # Parameters
    #   arrays: [Array<Array>|nil]
    #     The Arrays that the objects are within.
    def puts_lines(objects, arrays, lines)
      objects.each do |object|
        array = ::Array.try_convert(object) unless object.is_a?(::String)
        lines =
          if array.nil?
            puts_line(text_of(object), lines)
          elsif arrays&.any? { |outer| outer.equal?(array) }
            puts_line("[...]", lines)
          else
            puts_lines(array, arrays ? [*arrays, array] : [array], lines)
          end
      end
      lines
    end

    # Returns [String] the text of the object as an IO writes it, for each of these methods: a String itself, otherwise
    # its #to_s, or the text that `Object#to_s` returns, such as "#<Object:0x...>", when that is not a String.
    #
    # The text of a String subclass is returned as a String, since its #to_s can return other text, which the writer of
    # a gem would write instead, as `Bzip2::FFI::Writer#write` does.
    def text_of(object)
      text = object.is_a?(::String) ? object : object.to_s
      return text if text.instance_of?(::String)
      return ::String.new(text) if text.is_a?(::String)

      ::Kernel.instance_method(:to_s).bind_call(object)
    end

    # Returns [String|nil] the supplied lines with the line added, followed by a newline unless it ends with one, see
    # #newline_at_end?. Writes the lines first when the line cannot be combined with them, as Ruby combines Strings,
    # without changing its text, such as a line of Windows-1252 text that follows lines of UTF-8 text.
    #
    # A line of text that is not ASCII compatible, such as UTF-16LE, is written on its own, followed by a newline that
    # is written as a line on its own too, which a writer of text converts to the encoding that it writes, and a
    # writer of bytes writes as the byte that `IO#puts` writes.
    def puts_line(line, lines)
      if line.encoding.ascii_compatible?
        if lines.nil?
          # A String of its own, which the lines are added to, rather than the caller's.
          lines = ::String.new(line)
        elsif lines.encoding == line.encoding || ::Encoding.compatible?(lines, line)
          lines << line
        else
          write(lines)
          lines = ::String.new(line)
        end
        # The last byte, see #newline_at_end?.
        return line.getbyte(-1) == 10 ? lines : lines << "\n"
      end

      write(lines) if lines
      write(line)
      write("\n") unless newline_at_end?(line)
      nil
    end

    # Returns [true|false] whether the text ends with a newline, as `IO#puts` finds it: its last character in UTF-16 or
    # UTF-32, see NEWLINES, otherwise its last byte, so that an empty line does not.
    def newline_at_end?(text)
      newline = NEWLINES[text.encoding]
      return text.getbyte(-1) == 10 unless newline

      text.bytesize >= newline.bytesize && text.byteslice(-newline.bytesize, newline.bytesize).b == newline
    end

    # The writer of a gem that responds to `#write`, such as `Bzip2::FFI::Writer`, with the methods of Writable that it
    # lacks. Every other method is the writer's own, such as `#flush`, apart from returning self where the writer
    # returns itself, see #own_result, and from those of an IO that read, such as `#gets`, which raise NoMethodError
    # when the writer lacks them, rather than read the standard input, see `IOStreams::Delegation`.
    class Adapter < SimpleDelegator
      include Writable
      include Delegation

      private

      # Passes every other method on to the writer, as SimpleDelegator does, such as `#flush`, see #own_result.
      def method_missing(...) # rubocop:disable Style/MissingRespondToMissing -- SimpleDelegator answers for the writer
        own_result(super)
      end

      # Returns what a method of the writer returned, or self in its place when that is the writer, as `IO#flush` and
      # `IO#<<` return the IO, so that the application goes on writing with the methods of an IO that this class
      # supplies, rather than with the writer, which can lack them, such as `Bzip2::FFI::Writer`, whose `#flush` returns
      # it, and whose `#puts` is the private one of `Kernel`, so that `io.flush.puts("a")` writes as it does to an IO.
      def own_result(result)
        result.equal?(__getobj__) ? self : result
      end

      # Writes nothing for empty data, which some gems reject, such as `SymmetricEncryption::Writer` on JRuby, whose
      # OpenSSL raises `ArgumentError: data must not be empty` from `Cipher#update`, while an IO writes nothing.
      def write_data(data)
        return 0 if data.empty?

        __getobj__.write(data)
        data.bytesize
      end
    end

    # The stream that the writer of a format registered with `IOStreams.register_extension` yields, which responds to
    # `#write`, with the methods of an IO that write that it lacks, so that the code that writes a path works whichever
    # format its file name names, see `IOStreams::Builder#io_like`. Each method that it has is its own, such as its
    # `#puts` or `#flush`, as before IOStreams supplied the others, apart from `#write` of anything but one String, which
    # writes the text of each object, as `IO#write` does, and from returning self where the stream returns itself, such
    # as from its `#<<`, as `IO#<<` returns the IO, so that `io << "a" << "b"` and `(io << "a").puts("b")` write with
    # the methods that a Supplement supplies, see `IOStreams::Writable::Adapter#own_result`.
    class Supplement < Adapter
      # Returns the supplied stream in a Supplement, or the stream itself when it already responds to each method of an
      # IO that writes, those of Writable, such as an IO, a StringIO, or the stream of a format of IOStreams, or when it
      # does not respond to `#write`, which a Supplement writes with.
      #
      # Only public methods count, since every object has the private `#print`, `#puts`, `#printf` and `#putc` of
      # `Kernel`, which write to `$stdout`, rather than the stream.
      def self.for(stream)
        return stream unless stream.respond_to?(:write)
        return stream if Writable.public_instance_methods(false).all? { |name| stream.respond_to?(name) }

        new(stream)
      end

      # The stream's own `#write` for one String, otherwise the text of each object, see `IOStreams::Writable#write`,
      # also for the methods that a Supplement supplies, such as `#print` with several objects. Returns [Integer] the
      # number of bytes written, as `IO#write` does, which `IO.copy_stream` needs, whatever the stream's `#write`
      # returns.
      def write(*objects)
        return super unless objects.size == 1 && objects.first.instance_of?(::String)

        data = objects.first
        __getobj__.write(data)
        data.bytesize
      end

      def <<(object)
        own?(:<<) ? own_result(__getobj__ << object) : super
      end

      def print(...)
        own?(:print) ? own_result(__getobj__.print(...)) : super
      end

      def puts(...)
        own?(:puts) ? own_result(__getobj__.puts(...)) : super
      end

      def printf(...)
        own?(:printf) ? own_result(__getobj__.printf(...)) : super
      end

      def putc(...)
        own?(:putc) ? own_result(__getobj__.putc(...)) : super
      end

      private

      # Returns [true|false] whether the stream has the method itself, so that it is called rather than supplied.
      def own?(name)
        __getobj__.respond_to?(name)
      end
    end
  end
end
