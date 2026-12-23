# frozen_string_literal: true

require "stringio"

module IOStreams
  module Encrypted
    class Reader < IOStreams::Reader
      # The plaintext of a message, read a range at a time, see `IOStreams::RangeSource`, from the ranges of the source of
      # its bytes that hold the frames that cover each range, see `Reader.open_ranges`, which has read its header.
      #
      # Each frame but the final one holds the frame length of plaintext, so the byte of plaintext at offset p is in frame
      # p / frame length + 1, which starts after the header and the frames before it, see `IOStreams::Encrypted::Body`.
      # A range is read as one range of the source, from the first frame that covers it to the last, and each frame is
      # opened in turn, by its sequence number, once its tag verifies, so that a frame that was changed, or moved from
      # elsewhere, raises `IOStreams::Errors::Corrupt`, and the frames that the range does not cover are neither read nor
      # checked.
      #
      # The size of the plaintext, which a range that runs to the end, or past it, needs, is found from the size of the
      # source: the final frame is the one that the rest of the bytes after the frames before it hold, with the length
      # that it records. A signed message ends with a footer after its final frame, of up to `Footer::MAX_LENGTH` bytes,
      # so the frames that can be the final one, at most two for a frame length of more than 40 bytes, are each asked
      # for its first bytes, from the last, until one starts the final frame. A range that ends within the least
      # plaintext that the size of the source can hold does not need it.
      #
      # A source that does not know its size, such as a pipe, cannot seek either, so it reads its bytes up to the range
      # anyway: its frames are opened in turn from the first, as a whole read opens them, and the plaintext before the
      # range is discarded.
      #
      # Like every range, it proves only the frames that it reads: a message that was cut short after them is not
      # detected, and the signature of a signed message, which covers the whole message, is not verified. A frame that
      # it reads, which shows that the size of the source does not end the message where its frames do, raises
      # `IOStreams::Errors::Corrupt`.
      class Ranges
        include IOStreams::RangeSource

        # Parameters
        #   source: [IOStreams::RangeSource]
        #     The bytes of the message.
        #
        #   header: [IOStreams::Encrypted::Header]
        #     The header of the message, read from the start of the source, whose tag verified.
        #
        #   body: [IOStreams::Encrypted::Body]
        #     The frames of the message, which open them with its data key.
        #
        #   start: [IOStreams::Encrypted::Reader::Ranges::Start]
        #     The start of the message, which the header was read from.
        def initialize(source, header, body, start)
          @source        = source
          @header_length = header.length
          @signed        = header.suite.signed?
          @body          = body
          @rest          = start.rest
          @rest_end      = start.offset
          @final         = nil
          @size          = nil
        end

        # Returns [Integer] the number of bytes of the plaintext, from the size of the source, once its final frame is
        # found, or nil when the source does not know its size, such as a pipe.
        #
        # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` for a size that no message of
        # the frame length of its header is, such as that of a message that was cut short, or that more data follows.
        def size
          final_frame && @size
        end

        # Yields the stream of the plaintext of the supplied `IOStreams::ByteRange`, see `IOStreams::RangeSource#reader`,
        # which reads the frames that cover it, from the source, see Frames. A range that runs past the end of the
        # plaintext reads that within it, and one that starts at or after its end, or holds no bytes, reads none, without
        # reading any frames. Returns the result of the block.
        def reader(range, &)
          return yield(nothing) if range.empty?

          stored = @source.size
          return sequential(range, &) if stored.nil?

          least = least_size(stored)
          final = nil
          if range.endless? || range.stop > least
            final, least = final_frame
            range        = range.within(least)
            return yield(nothing) if range.empty?
          end

          first = @body.sequence_at(range.first)
          last  = @body.sequence_at(range.stop - 1)
          from  = @header_length + @body.offset(first)
          to    = @header_length + @body.offset(last) + @body.longest_frame
          @source.reader(ByteRange.new(from, to)) do |input|
            yield(Frames.new(input, @body.at(first), range, least: least, final: final))
          end
        end

        private

        # Returns [IOStreams::RangeWindow] a stream that holds no bytes.
        def nothing
          RangeWindow.new(StringIO.new("".b), length: 0)
        end

        # Yields the plaintext of the range of a source that does not know its size, read from its first frame, see
        # Ranges. The bytes that the header was read from, after the header, are read first, then those that follow them
        # in the source.
        def sequential(range)
          @source.reader(ByteRange.new(@rest_end)) do |input|
            yield(Frames.new(Joined.new(@rest, input), @body.at(1), range, least: 0, final: nil))
          end
        end

        # Returns [Integer] the least bytes of plaintext that the message holds, by the size of the source: those of the
        # frames of the bytes after the header, less the longest footer of a signed message.
        def least_size(stored)
          footer = @signed ? Footer::MAX_LENGTH : 0
          @body.plaintext_size(stored - @header_length - footer)
        end

        # Returns [Array(Integer, Integer)] the sequence number of the final frame, and the number of bytes of the
        # plaintext, found from the size of the source, see Ranges, or nil when it does not know its size.
        def final_frame
          return [@final, @size] if @final

          stored = @source.size
          return if stored.nil?

          body             = stored - @header_length
          sequence, length = @signed ? signed_final_frame(body) : @body.final_frame(body)
          raise(size_failure(stored)) unless sequence

          @final = sequence
          @size  = @body.position(sequence) + length
          [@final, @size]
        end

        # Returns [Array(Integer, Integer)] the sequence number of the final frame of the body of a signed message, of
        # the supplied number of bytes with its footer, and the plaintext that it holds, or nil when none of the frames
        # that can be the final one is: each of them is asked for its first bytes, the latest first, until one starts the
        # final frame, see `IOStreams::Encrypted::Body#final_frame_length`, which leaves the bytes of a footer after it.
        def signed_final_frame(body)
          footers = Footer::LENGTH_SIZE..Footer::MAX_LENGTH
          @body.final_frames(body - footers.max, body - footers.min).reverse_each do |sequence|
            offset = @header_length + @body.offset(sequence)
            head   = @source.read(ByteRange.new(offset, offset + Body::FINAL_HEAD_LENGTH))
            length = @body.final_frame_length(head, sequence)
            return [sequence, length] if length && footers.cover?(body - @body.size_ending(sequence, length))
          end
          nil
        end

        # Returns [IOStreams::Errors::StreamFailure] the failure for a source whose size is not that of a message.
        def size_failure(stored)
          footer = @signed ? ", then a footer of up to #{Footer::MAX_LENGTH} bytes" : ""
          Encrypted.corrupt("The encrypted data is #{stored} bytes, which does not end with a final frame, after its " \
                            "header of #{@header_length} bytes and frames of #{@body.frame_length} bytes of " \
                            "plaintext#{footer}: it was cut short, or more data follows it")
        end

        # Reads the plaintext of a range of a message, see `IOStreams::ChunkReader`, from the stored bytes of the frames
        # that cover it, opening each in turn with the body, see `IOStreams::Encrypted::Body#open`, and handing on its
        # plaintext within the range once its tag verifies. It ends at the end of the range, or of the final frame.
        #
        # A frame that shows that the size of the source does not end the message where its frames do raises: the final
        # frame, when its plaintext ends before the least that the size holds, or when it is not the frame that the size
        # ends with, and that frame, when it is not the final one.
        class Frames
          include ChunkReader

          # Parameters
          #   input: [#read]
          #     The stored bytes of the message, from the start of the first frame to open.
          #
          #   body: [IOStreams::Encrypted::Body]
          #     The frames of the message, which opens that frame next.
          #
          #   range: [IOStreams::ByteRange]
          #     The range of the plaintext to hand on, which that frame, or one after it, holds the start of.
          #
          #   least: [Integer]
          #     The least bytes of plaintext that the size of the source says the message holds, or 0 when it is not known.
          #
          #   final: [Integer]
          #     The sequence number of the final frame, which the size of the source ends with, or nil when it is not known.
          def initialize(input, body, range, least:, final:)
            @input    = input
            @body     = body
            @first    = range.first
            @stop     = range.stop
            @least    = least
            @final    = final
            @position = body.position(body.sequence)
            @ended    = false
          end

          def closed?
            false
          end

          private

          # Returns [String] the plaintext of the range in the next frame, or nil at the end of the range or of the final
          # frame, see `IOStreams::ChunkReader`.
          def next_chunk
            return if @ended || (@stop && @position >= @stop)

            sequence         = @body.sequence
            plaintext, final = Reader.tag_failure { @body.open(@input) }
            start            = @position
            @position       += plaintext.bytesize
            check(sequence, final)
            @ended = final

            from = [@first - start, 0].max
            to   = @stop ? [@stop - start, plaintext.bytesize].min : plaintext.bytesize
            to > from ? plaintext.byteslice(from, to - from) : "".b
          end

          # Raises when the frame of the supplied sequence number, which was just opened, shows that the size of the
          # source does not end the message where its frames do.
          def check(sequence, final)
            if final
              return if @position >= @least && (@final.nil? || sequence == @final)

              raise(Encrypted.corrupt("Frame #{sequence} of the encrypted data is its final frame, but its size holds " \
                                      "more frames: more data follows its final frame"))
            end
            return unless sequence == @final

            raise(Encrypted.corrupt("Frame #{sequence} of the encrypted data is not its final frame, though its size " \
                                    "ends with it: it was cut short"))
          end
        end

        # The bytes at the start of a message, read from its source a range of at least BLOCK_SIZE bytes at a time, as
        # they are asked for, so that its header is read with one request, or more when it is longer, see
        # `Reader.open_ranges`. Keeps the bytes that it read after those asked for, see #rest.
        class Start
          # The least bytes asked of the source at a time.
          BLOCK_SIZE = 4096

          # Returns [Integer] the offset of the source after the bytes read from it.
          attr_reader :offset

          # Parameters
          #   source: [IOStreams::RangeSource]
          #     The bytes of the message.
          def initialize(source)
            @source = source
            @buffer = String.new(encoding: Encoding::BINARY)
            @offset = 0
            @ended  = false
          end

          # Returns [String] the next bytes, up to the supplied number, as binary, fewer only at the end of the source, or
          # nil at its end, as `IO#read` does.
          def read(length)
            request(length - @buffer.bytesize) while @buffer.bytesize < length && !@ended
            return if @buffer.empty? && length.positive?

            @buffer.slice!(0, length)
          end

          # Returns [String] the bytes read from the source that have not been asked for, frozen.
          def rest
            @buffer.dup.freeze
          end

          private

          # Reads the next range of the source, of at least the supplied number of bytes.
          def request(missing)
            length  = [BLOCK_SIZE, missing].max
            data    = @source.read(ByteRange.new(@offset, @offset + length))
            @offset += data.bytesize
            @ended  = data.bytesize < length
            @buffer << data
          end
        end

        # Reads the supplied bytes, then those of the supplied input, as one input, see `IOStreams::Encrypted::Body#open`.
        class Joined
          def initialize(bytes, input)
            @bytes  = bytes
            @offset = 0
            @input  = input
          end

          # Returns [String] the next bytes, up to the supplied number, as binary, fewer only at the end of the input, or
          # nil at its end, as `IO#read` does.
          def read(length)
            data     = @bytes.byteslice(@offset, length) || "".b
            @offset += data.bytesize
            if data.bytesize < length
              more = @input.read(length - data.bytesize)
              data += more if more
            end
            data.empty? && length.positive? ? nil : data
          end
        end

        private_constant :Frames, :Joined
      end
    end
  end
end
