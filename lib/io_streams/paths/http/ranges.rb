# frozen_string_literal: true

module IOStreams
  module Paths
    class HTTP < IOStreams::Path
      # The bytes of the file at a url, as it is stored, read a range at a time, see `IOStreams::RangeSource`, each with
      # a GET request that names the range in a Range header, whose body is read as the caller reads it, see
      # `BodyReader`.
      #
      # A server that answers with 206 Partial Content sends the range, and a 206 that holds less of the range than the
      # server says the file does, as from a server that limits the bytes of each response, raises. One that ignores the
      # Range header and sends the whole file with 200 OK is read and discarded up to the range, and one that answers 416
      # Range Not Satisfiable for a range that starts at or after the end of the file sends none of it.
      #
      # Every request after the first names the ETag of the first response with If-Match, when it sent a strong one, so
      # that a file replaced while its ranges are read raises, rather than returning bytes of both.
      #
      # Used internally by the HTTP path, which makes each request, so that it supplies its url, headers and credentials,
      # follows redirects, checks the size of the body, and tags each failure.
      class Ranges
        include IOStreams::RangeSource

        # Parameters:
        #   request: [Proc]
        #     Called with the headers of a request for a range and a Proc, which it calls with the response before its
        #     body is read, and which returns whether to read it, calling the block that it is supplied with each chunk
        #     of the body.
        def initialize(request)
          @request = request
          @etag    = nil
          @size    = nil
          @sized   = false
        end

        # Returns [Integer|nil] the size of the file, from a response, requesting its first byte when no response has
        # told it yet, or nil when the server does not tell it.
        def size
          reader(ByteRange.new(0, 1)) { nil } unless @sized
          @size
        end

        # Yields the stream of the bytes of the supplied range, see `IOStreams::RangeSource#reader`. A range of no bytes
        # requests its first byte, so that a file that does not exist raises `IOStreams::Errors::NotFound`.
        #
        # Raises [IOStreams::Errors::CommunicationsFailure] before the block runs when the server sends a range that
        # starts after the one requested, or that ends before both it and the file do, when the server tells the size
        # of the file, as a server may that limits the bytes of each response, rather than returning fewer bytes, as if
        # the file ended there. A range that ends early, from a server that does not tell the size of the file, is read
        # as it is sent.
        def reader(range)
          skip        = 0
          on_response = lambda do |response|
            sent = response_bytes(response)
            next false if sent.nil?

            skip = bytes_before(range, *sent)
            true
          end
          request = ->(&each_chunk) { @request.call(headers(range), on_response, &each_chunk) }
          # Once the response has arrived, which BodyReader waits for, so that `skip` is known.
          BodyReader.open(request) { |body| yield(RangeWindow.new(body, skip: skip, length: range.length)) }
        end

        private

        # Returns [Integer] the number of bytes of the body to discard before the supplied range, from the offset of the
        # first byte that the body holds, and of the byte after its last, nil when it holds every byte to the end of the
        # file.
        #
        # Raises [IOStreams::Errors::CommunicationsFailure] when the body starts after the range, or ends before both
        # the range and the file do, when the size of the file is known.
        def bytes_before(range, sent_from, sent_stop)
          if sent_from > range.first
            raise(Errors::CommunicationsFailure, "The server sent the bytes from #{sent_from}, rather than from " \
                                                 "#{range.first}, which were requested")
          end

          # Without the size of the file, a body that ends before the range may end where the file does.
          wanted_stop = [range.stop, @size].compact.min if @size
          if sent_stop && wanted_stop && !range.empty? && sent_stop < wanted_stop
            raise(Errors::CommunicationsFailure, "The server sent the bytes to #{sent_stop - 1}, rather than to " \
                                                 "#{wanted_stop - 1}, of the bytes #{range} of a file of #{@size} " \
                                                 "bytes that were requested")
          end

          range.first - sent_from
        end

        # Returns [Hash<String, String>] the headers of a request for the range, with the If-Match of the first response.
        def headers(range)
          last    = range.empty? ? range.first : range.last
          headers = {"Range" => "bytes=#{range.first}-#{last}"}
          headers["If-Match"] = @etag if @etag
          headers
        end

        # Returns [Array(Integer, Integer|nil)|nil] the offset of the first byte of the body of the response, and of the
        # byte after its last: those of the range of a 206, 0 and nil for the whole file, or nil for a 416, which holds
        # none of it. Notes its size and ETag first.
        #
        # Raises [IOStreams::Errors::CommunicationsFailure] for a 206 without a range that the client can read.
        def response_bytes(response)
          note(response)
          case response.code
          when "416"
            nil
          when "206"
            sent = response["content-range"].to_s.match(%r{\Abytes (\d+)-(\d+)/})
            raise(Errors::CommunicationsFailure, "The server sent a range without a Content-Range") unless sent

            [Integer(sent[1]), Integer(sent[2]) + 1]
          else
            [0, nil]
          end
        end

        # Notes, from the first response, the size of the file, from the Content-Range of a 206 or 416, or the
        # Content-Length of a 200, which holds the whole file, and its ETag when it is a strong one, see #headers, which a
        # weak one, starting with `W/`, cannot be compared with.
        def note(response)
          return if @sized

          total  = response["content-range"].to_s[%r{/(\d+)\z}, 1]
          @size  = total ? Integer(total) : (response.content_length if response.code == "200")
          @sized = true
          etag   = response["etag"]
          @etag  = etag if etag && !etag.start_with?("W/")
        end
      end
    end
  end
end
