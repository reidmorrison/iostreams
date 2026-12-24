# frozen_string_literal: true

module IOStreams
  # Internal: reads a range of the bytes of an input as an IO, see `IOStreams::ChunkReader`: it reads and discards the
  # supplied number of bytes first, such as the bytes before a range of a pipe, which cannot seek, or of the whole body
  # of an HTTP response from a server that sends the whole file rather than a range, then reads up to the supplied
  # length of bytes, a block at a time as the caller reads them, or every byte to the end of the input without one.
  #
  # The input is read with `#read(length)`, which returns nil at its end, as an IO does, and is never closed, since it
  # belongs to whoever opened it.
  class RangeWindow
    include ChunkReader

    # The number of bytes read from the input at a time.
    BLOCK_SIZE = 65_536

    # Returns [Integer] the number of bytes that have been read from the input, including those discarded.
    attr_reader :consumed

    # Parameters:
    #   input: [#read]
    #     Supplies the bytes, from the first of those to discard.
    #
    #   skip: [Integer]
    #     The number of bytes to read and discard before the range, none of which are read for a range of no bytes.
    #
    #   length: [Integer|nil]
    #     The number of bytes of the range, or nil to read to the end of the input.
    def initialize(input, skip: 0, length: nil, block_size: BLOCK_SIZE)
      @input      = input
      @skip       = length&.zero? ? 0 : skip
      @remaining  = length
      @block_size = block_size
      @consumed   = 0
    end

    def closed?
      false
    end

    private

    # Returns [String] the next block of the range, or nil at its end, or at the end of the input, see `ChunkReader`.
    def next_chunk
      discard while @skip.positive?
      return if @remaining&.zero?

      chunk = input_read(@remaining ? [@block_size, @remaining].min : @block_size)
      return if chunk.nil?

      @remaining -= chunk.bytesize if @remaining
      chunk
    end

    # Reads and discards up to a block of the bytes before the range, ending at the end of the input.
    def discard
      chunk  = input_read([@block_size, @skip].min)
      @skip  = chunk ? @skip - chunk.bytesize : 0
      # An input at its end has no bytes of the range either.
      @remaining = 0 if chunk.nil?
    end

    # Returns [String|nil] up to the supplied number of bytes of the input, or nil at its end, counting those read.
    def input_read(length)
      chunk = @input.read(length)
      return if chunk.nil? || chunk.empty?

      @consumed += chunk.bytesize
      chunk
    end
  end
end
