# frozen_string_literal: true

module IOStreams
  module Encrypted
    # Reads the fields of the message format from an IO, one whole field at a time: bytes, and unsigned big-endian
    # integers of 1, 2 or 4 bytes. A field whose length the data holds is read only once that length has been read,
    # and a read never asks for more than the field, so that a length that the data does not back allocates nothing.
    #
    # Data that ends within a field raises `IOStreams::Errors::StreamFailure` tagged as `IOStreams::Errors::Corrupt`,
    # naming the field.
    class FieldReader
      # Parameters
      #   input: [#read]
      #     The IO to read from, which returns up to the number of bytes asked for, fewer only at its end.
      #
      #   source: [String]
      #     What is read, which starts the message of a failure, such as "The encrypted data".
      def initialize(input, source)
        @input  = input
        @source = source
        @read   = false
      end

      # Returns [String] the next `length` bytes, as binary.
      #
      # Parameters
      #   field: [String]
      #     The field that the bytes are, for the message of a failure, such as "the header's message ID".
      def bytes(length, field)
        return String.new(encoding: Encoding::BINARY) if length.zero?

        data = @input.read(length)
        if data.nil? || data.bytesize < length
          raise(Encrypted.corrupt(@read || !data.to_s.empty? ? "#{@source} ends within #{field}" : "#{@source} is empty"))
        end

        @read = true
        data.b
      end

      # Returns [Integer] the next byte.
      def uint8(field)
        bytes(1, field).getbyte(0)
      end

      # Returns [Integer] the next 2 bytes, as an unsigned big-endian integer.
      def uint16(field)
        bytes(2, field).unpack1("n")
      end

      # Returns [Integer] the next 4 bytes, as an unsigned big-endian integer.
      def uint32(field)
        bytes(4, field).unpack1("N")
      end

      # Returns [String] the bytes of a field that its length precedes, as an unsigned big-endian integer of 2 bytes.
      def sized(field)
        bytes(uint16("the length of #{field}"), field)
      end

      # Returns [true|false] whether all of the data has been read.
      def eof?
        @input.eof?
      end
    end
  end
end
