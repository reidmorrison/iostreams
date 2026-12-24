# frozen_string_literal: true

module IOStreams
  module Paths
    class S3 < IOStreams::Path
      # The bytes of an S3 object, read a range at a time, see `IOStreams::RangeSource`, each range a block of up to
      # `RangeReader::RANGE_SIZE` bytes at a time as the caller reads it, see `RangeReader`.
      #
      # Every request after the first is for the same object as the first, by its version id, or by its ETag when the
      # bucket is not versioned, so that an object replaced while it is read raises `Aws::S3::Errors::PreconditionFailed`,
      # rather than returning bytes of both, also across the ranges that a stream format asks for in turn.
      #
      # Used internally by the S3 path, which makes each `get_object` request, so that it supplies its bucket, key and
      # options, and tags each failure.
      class Ranges
        include IOStreams::RangeSource

        # Returns [Integer|nil] the size of the object, once a response has told it, see #size.
        attr_reader :known_size

        # Parameters:
        #   request: [Proc]
        #     Makes a `get_object` request for the object with the supplied parameters, and returns its response.
        def initialize(request, block_size: RangeReader::RANGE_SIZE)
          @request    = request
          @block_size = block_size
          @known_size = nil
          @same       = nil
        end

        # Returns [Integer] the size of the object, requesting its first byte when no response has told it yet.
        def size
          bytes(0, 0) unless @known_size
          @known_size
        end

        # Yields the stream of the bytes of the supplied range, see `IOStreams::RangeSource#reader` and `RangeReader`.
        def reader(range)
          yield(RangeReader.new(self, range, range_size: @block_size))
        end

        # Returns [String] the bytes of the object from offset `first` to offset `last`, as many as it holds, as binary,
        # or "" when it holds none from `first`. A response without a range holds the whole object, so every byte from
        # `first` to its end is returned, rather than request the rest again.
        #
        # S3 cannot return a range of an empty object, nor one that starts at or after the end of the object, and answers
        # `InvalidRange` for them: the whole object is requested instead when the range starts at 0, so that an empty
        # object is read as S3 returns it, and "" is returned for any other range.
        def bytes(first, last)
          response = range_response(first, last)
          return "".b unless response

          body  = response.body.read.force_encoding(Encoding::BINARY)
          range = response.content_range
          @known_size ||= total_size(range, body)
          return body if range

          body.byteslice(first..) || "".b
        end

        private

        # Returns the response to a request for the bytes from `first` to `last`, the whole object when S3 cannot return
        # a range of it from 0, or nil when it cannot from `first`, see #bytes.
        def range_response(first, last)
          request(range: "bytes=#{first}-#{last}")
        rescue Aws::S3::Errors::InvalidRange
          request if first.zero?
        end

        # Makes a `get_object` request with the supplied parameters, for the object of the first response, see #initialize.
        # The path loads the AWS SDK before it reads, see `Sdk.load`.
        def request(**params)
          response = @request.call(**params, **@same.to_h)
          @same ||= response.version_id ? {version_id: response.version_id} : {if_match: response.etag}.compact
          response
        end

        # Returns [Integer] the size of the object from the Content-Range of a response, such as `bytes 0-8388607/20971520`,
        # or the size of the body of a response without one, which holds the whole object.
        def total_size(content_range, body)
          return body.bytesize unless content_range

          total = content_range.split("/").last
          total == "*" ? nil : Integer(total)
        end
      end
    end
  end
end
