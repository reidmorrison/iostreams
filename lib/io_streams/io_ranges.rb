# frozen_string_literal: true

module IOStreams
  # Internal: the bytes of an IO, read a range at a time, see `IOStreams::RangeSource`: those of a local file, or of an
  # IO supplied to `IOStreams.stream`, counted from where it is when the source is created, so that a range is of the
  # bytes that `#read` would return.
  #
  # An IO that can seek, such as a `File` or a `StringIO`, is read from the start of each range. One that cannot, such
  # as a pipe or a socket, is read and discarded up to it, so its ranges can only be read in turn, each after the one
  # before it, and its size is not known.
  #
  # The IO is never closed, since it belongs to whoever opened it, and is left after the last byte that was read.
  class IORanges
    include RangeSource

    def initialize(io)
      @io       = io
      @origin   = self.class.position(io)
      @consumed = 0
    end

    # Returns [Integer|nil] the position of the supplied IO, or nil when it cannot seek, such as a pipe, whose #pos
    # raises Errno::ESPIPE, or Errno::EPIPE on JRuby.
    def self.position(io)
      return unless io.respond_to?(:seek) && io.respond_to?(:pos)

      io.pos
    rescue Errno::ESPIPE, Errno::EPIPE, NotImplementedError
      nil
    end

    # Returns [Integer|nil] the number of bytes from where the IO was when this source was created to its end, or nil
    # when it cannot seek, or does not know its size.
    def size
      return unless @origin && @io.respond_to?(:size)

      [@io.size - @origin, 0].max
    end

    # Yields the stream of the bytes of the supplied range, see `IOStreams::RangeSource#reader`.
    #
    # Raises ArgumentError for a range of an IO that cannot seek that starts before the end of the bytes already read.
    def reader(range)
      if @origin
        @io.seek(@origin + range.first)
        return yield(RangeWindow.new(@io, length: range.length))
      end

      if range.first < @consumed
        raise(ArgumentError, "Cannot read bytes #{range} of an IO that cannot seek, such as a pipe, once byte " \
                             "#{@consumed} has been read")
      end

      window = RangeWindow.new(@io, skip: range.first - @consumed, length: range.length)
      begin
        yield(window)
      ensure
        @consumed += window.consumed
      end
    end
  end
end
