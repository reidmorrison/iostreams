# frozen_string_literal: true

module IOStreams
  module Paths
    class S3 < IOStreams::Path
      # Reads a range of an S3 object, from its start to its end by default, one range of up to `RANGE_SIZE` bytes at a
      # time as the caller reads it, in the caller's thread, so that the object is not downloaded into a temp file first,
      # and only one range is held in memory.
      #
      # Every range is read from the same object, see `Ranges`, which makes each request.
      class RangeReader
        include ChunkReader

        # The number of bytes requested at a time.
        RANGE_SIZE = 8 * 1024 * 1024

        # Options that choose the bytes of the object to read, which a range would replace.
        RANGE_OPTIONS = %i[range part_number].freeze

        # Returns [true|false] whether the object can be read by ranges with these `get_object` options.
        def self.supports?(option_names)
          !option_names.intersect?(RANGE_OPTIONS)
        end

        # Requests the first range, so that a failure of the request, such as an object that does not exist, raises
        # before the object is read, and before `#copy_from` opens its target, as the HTTP `BodyReader` does. A range of
        # no bytes requests the size of the object instead, see `Ranges#size`, so that it raises too.
        #
        # Parameters:
        #   ranges: [IOStreams::Paths::S3::Ranges]
        #     Makes the requests, each for the same object.
        #
        #   range: [IOStreams::ByteRange]
        #     The bytes of the object to read, every byte by default.
        def initialize(ranges, range = ByteRange.new(0), range_size: RANGE_SIZE)
          @ranges     = ranges
          @range_size = range_size
          @position   = range.first
          @stop       = range.stop
          @ranges.size if range.empty?
          eof?
        end

        def closed?
          false
        end

        private

        # Requests the next range. Returns [String] the range, or nil at the end of the range or of the object, see
        # `ChunkReader`.
        def next_chunk
          stop = [@stop, @ranges.known_size].compact.min
          return if stop && @position >= stop

          last  = @position + @range_size - 1
          last  = [last, stop - 1].min if stop
          chunk = @ranges.bytes(@position, last)
          # A response without a range holds the rest of the object, see `Ranges#bytes`.
          chunk = chunk.byteslice(0, stop - @position) if stop && chunk.bytesize > stop - @position
          @position += chunk.bytesize
          return chunk unless chunk.empty?

          # Rather than ending the object early.
          size = @ranges.known_size
          return unless size && @position < size

          raise(Errors::CommunicationsFailure, "S3 returned no data at byte #{@position} of #{size}")
        end
      end
    end
  end
end
