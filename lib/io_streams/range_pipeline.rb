# frozen_string_literal: true

module IOStreams
  # Internal: reads a range of the bytes that the application reads through the streams of a pipeline, see
  # `IOStreams::Builder#pipeline`, from a source of the bytes below them, such as those that a path stores, see
  # `IOStreams::RangeSource`, so that only the bytes that the range needs are read, see `IOStreams::Stream#reader` with
  # `range:`.
  #
  # Without any streams the range is of the bytes of the source. Otherwise the format of the stream closest to the data
  # is given the source, and yields a source of its own data, which the format of the stream above it is given, and so
  # on, see `IOStreams::StreamFormat#open_ranges`, and the range is read from the source of the stream closest to the
  # application. So each format maps a range of its data to ranges of the bytes below it, without knowing where they
  # are stored, and each source reads ranges of its bytes without knowing the streams.
  class RangePipeline
    # Parameters:
    #   pipeline: [Hash<Symbol:Hash>]
    #     The streams with their options, in order from the one closest to the application, see
    #     `IOStreams::Builder#pipeline`.
    #
    #   file_name: [String|nil]
    #     The name of the file, which a format can take its options from, see `IOStreams::StreamFormat#open_stream`.
    def initialize(pipeline, file_name: nil)
      @pipeline  = pipeline
      @file_name = file_name
    end

    # Raises ArgumentError when a range cannot be read through the streams, so that it raises before anything is opened:
    # - for the encode stream, which converts the text of an encoding set with `IOStreams::Stream#encoding`, since a range
    #   of bytes can start or end within a character, which it cannot convert, and
    # - for each other stream whose format cannot read a range of its data without reading every byte before it, such
    #   as gzip, see `IOStreams::StreamFormat#reads_ranges?`, naming #raw, which reads a range of the bytes as stored.
    def check
      if @pipeline.key?(:encode)
        raise(ArgumentError, "A range of bytes cannot be read with #encoding, since a range can start or end within a " \
                             "character: read the range without it, which returns binary bytes, and convert them, " \
                             "such as with String#force_encoding")
      end

      @pipeline.each_key do |stream|
        next if reads_ranges?(stream)

        raise(ArgumentError, "A range of the data of #{@file_name || 'the stream'} cannot be read through its " \
                             "#{stream.inspect} stream, which cannot read a range of its data without reading every " \
                             "byte before it. Use #raw to read a range of the bytes as they are stored, such as " \
                             "path.raw.read(range: 0..1023)")
      end
      nil
    end

    # Yields the stream of the supplied range of the bytes that the application reads, with the methods of an IO that
    # read, see `IOStreams::ChunkReader::Supplement`. Returns the result of the block. Call #check before the source is
    # opened.
    #
    # Parameters:
    #   source: [IOStreams::RangeSource]
    #     The bytes below the streams.
    #
    #   range: [IOStreams::ByteRange]
    #
    #   display_name: [String|nil]
    #     The name that identifies the file in failures, such as the url of a path, see `IOStreams::Builder#reader`.
    def reader(source, range, display_name: nil, &block)
      open_ranges(@pipeline.keys.reverse, source, display_name || @file_name) do |top|
        top.reader(range) { |io| block.call(ChunkReader::Supplement.for(io)) }
      end
    end

    private

    # Returns [true|false] whether the format of the stream reads a range of its data from ranges of the bytes below it,
    # see `IOStreams::StreamFormat#reads_ranges?`. A format that answers its other methods itself, rather than extending
    # `IOStreams::StreamFormat`, and so does not answer it, does not, see `IOStreams::StreamFormat::INTERNAL_METHODS`.
    def reads_ranges?(stream)
      format = stream_format(stream)
      format.respond_to?(:reads_ranges?) && format.reads_ranges?
    end

    # Yields the source of the data of the last of the supplied streams, which are in order from the one closest to the
    # data: the supplied source, the bytes below the first one, when there are none, otherwise the source that the
    # format of the first one yields, which the format of the next one is given, and so on.
    def open_ranges(streams, source, display_name, &block)
      return yield(source) if streams.empty?

      stream, *above = streams
      stream_format(stream).open_ranges(
        source, @pipeline[stream], name: stream, file_name: @file_name, display_name: display_name
      ) { |data| open_ranges(above, data, display_name, &block) }
    end

    def stream_format(stream)
      Builder.find_format(stream) || raise(ArgumentError, "Unknown Stream type: #{stream.inspect}")
    end
  end
end
