# frozen_string_literal: true

module IOStreams
  # A range of the offsets of bytes, counted from 0: from `first` up to, but not including, `stop`, or to the end of the
  # bytes when `stop` is nil, such as the range that a caller reads with `IOStreams::Stream#read(range:)`, see .from.
  #
  # Internal: a source of bytes that reads them by ranges is asked for them by one, see `IOStreams::RangeSource`. It is
  # frozen, and holds only Integers, so that it can be shared, such as by a Ractor.
  class ByteRange
    attr_reader :first, :stop

    # Returns [IOStreams::ByteRange] the range of the supplied Ruby Range of byte offsets, inclusive or exclusive, such as
    # `1_000..1_999` or `1_000...2_000` for the 1,000 bytes from offset 1,000, or `1_000..` for every byte from it. A
    # range of no bytes, such as `5...5`, or `5..4`, which `first..(first + length - 1)` makes of a length of 0, reads none.
    #
    # Raises ArgumentError, so that a range is never read as other bytes than the caller meant:
    # - for anything but a Range,
    # - for a range without a start, such as `..999`: supply `0..999` instead, which says where it starts,
    # - for an offset that is not an Integer, such as `0.5..1`,
    # - for a negative offset, such as `-100..`, which Ruby's `String#byteslice` counts from the end, since the size of a
    #   file is only known once it is asked for, see `IOStreams::Path#size`, and
    # - for a range that ends before it starts, such as `10..5`, other than a range of no bytes, see above.
    def self.from(range)
      unless range.is_a?(Range)
        raise(ArgumentError, "range: must be a Range of byte offsets, such as 0..1023, not #{range.inspect}")
      end
      if range.begin.nil?
        raise(ArgumentError, "range: must start at a byte offset, counted from 0, such as 0..999 rather than " \
                             "#{range.inspect}")
      end

      bounds = [range.begin, range.end].compact
      unless bounds.all?(Integer)
        raise(ArgumentError, "The offsets of range: must be Integers, such as 0..1023, not #{range.inspect}")
      end
      if bounds.any?(&:negative?)
        raise(ArgumentError, "range: cannot hold a negative offset, since its offsets count the bytes from the start, " \
                             "not from the end: #{range.inspect}")
      end

      stop = range.end && (range.exclude_end? ? range.end : range.end + 1)
      raise(ArgumentError, "range: ends before it starts: #{range.inspect}") if stop && stop < range.begin

      new(range.begin, stop)
    end

    # Parameters:
    #   first: [Integer]
    #     The offset of the first byte of the range, 0 or more.
    #
    #   stop: [Integer|nil]
    #     The offset after the last byte of the range, `first` for a range of no bytes, or nil for every byte from
    #     `first` to the end.
    #
    # Raises ArgumentError for an offset that is not an Integer of 0 or more, or a `stop` before `first`.
    def initialize(first, stop = nil)
      unless first.is_a?(Integer) && !first.negative?
        raise(ArgumentError, "The first offset of a byte range must be an Integer of 0 or more, not #{first.inspect}")
      end
      unless stop.nil? || (stop.is_a?(Integer) && stop >= first)
        raise(ArgumentError, "The stop of a byte range must be nil or an Integer of #{first} or more, not #{stop.inspect}")
      end

      @first = first
      @stop  = stop
      freeze
    end

    # Returns [Integer|nil] the offset of the last byte of the range, `first - 1` for a range of no bytes, or nil when it
    # runs to the end, as the `last` of a byte range of an HTTP `Range` header counts it.
    def last
      stop && (stop - 1)
    end

    # Returns [Integer|nil] the number of bytes in the range, or nil when it runs to the end.
    def length
      stop && (stop - first)
    end

    # Returns [true|false] whether the range holds no bytes, such as `5...5`.
    def empty?
      stop == first
    end

    # Returns [true|false] whether the range runs to the end of the bytes.
    def endless?
      stop.nil?
    end

    # Returns [IOStreams::ByteRange] the part of this range within bytes of the supplied size: the bytes of the range up
    # to the end, and none, from `size`, when it starts at or after the end. Returns self when the size is nil, unknown.
    def within(size)
      return self if size.nil? || (stop && stop <= size)

      start = [first, size].min
      self.class.new(start, size)
    end

    def ==(other)
      other.is_a?(ByteRange) && other.first == first && other.stop == stop
    end

    alias eql? ==

    def hash
      [self.class, first, stop].hash
    end

    # Returns [String] the range as an exclusive Ruby Range, such as `1000...2000`, or `1000..` when it runs to the end.
    def to_s
      stop ? "#{first}...#{stop}" : "#{first}.."
    end

    def inspect
      "#<#{self.class.name} #{self}>"
    end
  end
end
