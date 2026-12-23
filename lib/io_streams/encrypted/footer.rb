# frozen_string_literal: true

module IOStreams
  module Encrypted
    # The footer of a signed message, which follows its final frame: the length of its signature, as an unsigned
    # big-endian integer of 2 bytes, then the signature, see Signature. A message of a suite that does not sign has
    # none. See data-format/message-footer.md of the specification:
    # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/data-format/message-footer.md
    class Footer
      # The number of bytes of the length of the signature.
      LENGTH_SIZE = 2

      # The most bytes of the footer of a signature that can verify, see `IOStreams::Encrypted::Signature::MAX_LENGTH`,
      # which finds where the final frame of a signed message ends from the size of the message, see
      # `IOStreams::Encrypted::Reader::Ranges`.
      MAX_LENGTH = LENGTH_SIZE + Signature::MAX_LENGTH

      # Returns [String] the signature, as binary, frozen.
      attr_reader :signature

      # Returns [IOStreams::Encrypted::Footer] the footer that the input holds where the final frame of its message
      # ends, reading nothing after it.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` when the input ends before the
      # footer, or within it.
      #
      # Parameters
      #   input: [#read]
      #     The IO that holds the message, where its final frame ends.
      def self.read(input)
        size = input.read(LENGTH_SIZE)
        if size.nil? || size.empty?
          raise(Encrypted.corrupt("The encrypted data ends after its final frame, without the footer that holds its " \
                                  "signature: it was cut short"))
        end
        if size.bytesize < LENGTH_SIZE
          raise(Encrypted.corrupt("The encrypted data ends within the length of the signature in its footer"))
        end

        length    = size.unpack1("n")
        signature = length.zero? ? "" : input.read(length)
        if signature.nil? || signature.bytesize < length
          raise(Encrypted.corrupt("The encrypted data ends within the signature in its footer"))
        end

        new(signature)
      end

      private_class_method :new

      def initialize(signature)
        @signature = signature.b.freeze
        freeze
      end
    end
  end
end
