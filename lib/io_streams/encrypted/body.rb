# frozen_string_literal: true

module IOStreams
  module Encrypted
    # The body of a message with framed content: the frames that follow its header, numbered from 1, each sealing up
    # to the frame length of plaintext on its own, and the final frame, which seals the rest, and is the only one that
    # may hold less, including none. It seals each frame in turn as the writer asks, and opens each one in turn as the
    # reader asks, so that it knows how many it has sealed or opened.
    #
    # A frame holds its sequence number, its IV and its ciphertext followed by its tag; the final frame starts with
    # the end marker, 0xFFFFFFFF, before its sequence number, and holds the length of its ciphertext before it. Each
    # integer is unsigned and big-endian, in 4 bytes. The IV of a frame is its sequence number, in 12 bytes, and the
    # associated data of its tag is the message ID, the type of the frame, its sequence number, in 4 bytes, and the
    # length of its plaintext, in 8 bytes, so that a frame moved to another message, or to another place in the same
    # message, or a frame that is not the final one taking its place, does not verify. See data-format/message-body.md
    # and data-format/message-body-aad.md of the specification:
    # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/data-format/message-body.md
    class Body
      # The type of a frame in the associated data of its tag, but the final frame.
      FRAME = "AWSKMSEncryptionClient Frame".b.freeze

      # The type of the final frame in the associated data of its tag.
      FINAL_FRAME = "AWSKMSEncryptionClient Final Frame".b.freeze

      # What the final frame starts with, where any other frame starts with its sequence number, which therefore can
      # never be this number. The final frame can.
      END_MARKER = 0xFFFF_FFFF

      # Returns [Integer] the sequence number of the next frame that is sealed or opened, from 1.
      attr_reader :sequence

      # Returns [Integer] the number of bytes of plaintext in each frame but the final one.
      attr_reader :frame_length

      # Parameters
      #   frame_key: [String]
      #     The key of the frames, which the suite derives from the data key, see `IOStreams::Encrypted::Suite#derive`.
      #
      #   message_id: [String]
      #     The message ID of the header.
      #
      #   frame_length: [Integer]
      #     The number of bytes of plaintext in each frame but the final one, which holds at most this many.
      def initialize(frame_key, message_id, frame_length)
        @frame_key    = frame_key
        @message_id   = message_id
        @frame_length = frame_length
        @sequence     = 1
      end

      # Returns [String] the next frame, which holds the supplied plaintext of the frame length, as binary.
      #
      # Raises ArgumentError when the plaintext is not the frame length, and RangeError when the message already holds
      # as many frames as the format can number, so that only the final frame can follow, which the frame length
      # decides: 4,294,967,294 frames of 64 KiB hold 256 TiB.
      def seal(plaintext)
        unless plaintext.bytesize == @frame_length
          raise(ArgumentError, "A frame holds #{@frame_length} bytes of plaintext, not #{plaintext.bytesize}")
        end
        if @sequence == END_MARKER
          raise(RangeError, "The data is longer than an encrypted file holds in frames of #{@frame_length} bytes: " \
                            "write it with a larger frame_length")
        end

        frame = [@sequence].pack("N") << iv << sealed(plaintext, FRAME)
        @sequence += 1
        frame
      end

      # Returns [String] the final frame, which holds the supplied plaintext, of up to the frame length, as binary.
      def seal_final(plaintext)
        if plaintext.bytesize > @frame_length
          raise(ArgumentError, "The final frame holds at most #{@frame_length} bytes of plaintext, not #{plaintext.bytesize}")
        end

        frame = [END_MARKER, @sequence].pack("NN") << iv << [plaintext.bytesize].pack("N") << sealed(plaintext, FINAL_FRAME)
        @sequence += 1
        frame
      end

      # Returns [Array(String, true|false)] the plaintext of the next frame that the input holds, once its tag verifies,
      # as binary, and whether it is the final frame.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` when the input ends before the
      # final frame, or within a frame, or the frame is not the next one, its final frame is longer than the frame
      # length, or its tag does not verify.
      #
      # Parameters
      #   input: [#read]
      #     The IO that holds the message, where its previous frame, or its header, ends.
      def open(input)
        marker = input.read(4)
        if marker.nil? || marker.empty?
          raise(Encrypted.corrupt("The encrypted data ends after #{ending}, without its final frame: it was cut short"))
        end

        name   = "frame #{@sequence}"
        number = field(marker, 4, "the sequence number of #{name}").unpack1("N")
        final  = number == END_MARKER
        number = read(input, 4, "the sequence number of #{name}").unpack1("N") if final
        check_number(number, final)
        check_iv(read(input, Cipher::IV_LENGTH, "the IV of #{name}"))

        length = final ? final_length(read(input, 4, "the length of #{name}").unpack1("N")) : @frame_length
        sealed = read(input, length + Cipher::TAG_LENGTH, final ? "the final #{name}" : name)
        plaintext = Cipher.open(key: @frame_key, iv: iv, aad: aad(final ? FINAL_FRAME : FRAME, length), sealed: sealed)
        @sequence += 1
        [plaintext, final]
      end

      private

      # Returns [String] the IV of the frame of the current sequence number.
      def iv
        [0, 0, @sequence].pack("NNN")
      end

      # Returns [String] the associated data of the frame of the current sequence number, of the supplied type, which
      # holds the supplied number of bytes of plaintext.
      def aad(type, length)
        @message_id + type + [@sequence, length].pack("NQ>")
      end

      # Returns [String] the ciphertext of the plaintext, followed by its tag.
      def sealed(plaintext, type)
        Cipher.seal(key: @frame_key, iv: iv, aad: aad(type, plaintext.bytesize), plaintext: plaintext)
      end

      # Returns [String] the next bytes of the input, of the supplied length, as binary.
      def read(input, length, name)
        field(input.read(length), length, name)
      end

      # Returns [String] the supplied bytes as binary, when they are of the supplied length, read from the input.
      def field(data, length, name)
        raise(Encrypted.corrupt("The encrypted data ends within #{name}")) if data.nil? || data.bytesize < length

        data.encoding == Encoding::BINARY ? data : data.b
      end

      def check_number(number, final)
        return if number == @sequence

        kind = final ? "final frame" : "frame"
        raise(Encrypted.corrupt("The encrypted data holds a #{kind} numbered #{number} where frame #{@sequence} belongs: " \
                                "its frames were moved, removed or changed"))
      end

      def check_iv(frame_iv)
        return if frame_iv == iv

        raise(Encrypted.corrupt("The IV of frame #{@sequence} of the encrypted data is not the one of its sequence " \
                                "number: the frame was changed"))
      end

      # Returns [Integer] the length of the final frame, once it is shown to be no more than the frame length.
      def final_length(length)
        return length if length <= @frame_length

        raise(Encrypted.corrupt("The final frame of the encrypted data holds #{length} bytes, more than its frame " \
                                "length of #{@frame_length}"))
      end

      # Returns [String] what the data holds before the frame of the current sequence number.
      def ending
        case @sequence
        when 1 then "its header"
        when 2 then "frame 1"
        else "frames 1 to #{@sequence - 1}"
        end
      end
    end
  end
end
