# frozen_string_literal: true

module IOStreams
  # Internal: the bytes below a stream, read a range at a time, such as the bytes that a path stores, see
  # `IOStreams::Stream#reader` with `range:`, or those that the format of the stream below reads.
  #
  # A path, or the stream of an IO, opens one to read a range of its bytes, and the format of a stream that reads a range
  # of its own data from ranges of the bytes below it, see `IOStreams::StreamFormat#open_ranges`, is given one, which it
  # asks for each range that it needs, in turn, such as its header and then the parts of its data that a range covers,
  # without knowing where the bytes are stored.
  #
  # The class that includes it, one for each store, supplies:
  #   #size [Integer|nil]
  #     The number of bytes, or nil when the store cannot tell it without reading them all, such as a pipe.
  #
  #   #reader(range) { |io| ... }
  #     Yields a stream of the bytes of the supplied `IOStreams::ByteRange`, which the block reads as an IO in the `:stream`
  #     mode, such as with `io.read(length)`, as a `IOStreams::ChunkReader`. A range that runs past the end of the bytes
  #     reads those within them, and one that starts at or after their end reads none. Returns the result of the block.
  #     It makes the first request of the store before the block runs, including for a range of no bytes, so that a file
  #     that does not exist raises `IOStreams::Errors::NotFound` before anything is read, as a whole read does.
  #
  # Every range is read from the same file, so that one that was replaced since the first range was read raises, rather
  # than returning bytes of each, where the store can tell them apart, such as by the version or ETag of an S3 object.
  module RangeSource
    # Returns [String] the bytes of the supplied `IOStreams::ByteRange`, as binary, see #reader.
    def read(range)
      reader(range, &:read)
    end
  end
end
