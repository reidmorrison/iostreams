# frozen_string_literal: true

module IOStreams
  module Encrypted
    # The signature of a message in the signed suite 0x0578: ECDSA with the curve P-384 and SHA-384, over the bytes of
    # its header and body in the order that they are read, which it hashes as they are read, so that only the hash is
    # held. The writer of the message generated the key pair for that one message, put the public key in its encryption
    # context, under `IOStreams::Encrypted::Context::PUBLIC_KEY`, signed the message, and discarded the private key.
    # Its footer holds the signature, see Footer. See data-format/message-footer.md, framework/algorithm-suites.md and
    # framework/transitive-requirements.md#ecdsa of the specification:
    # https://github.com/awslabs/aws-encryption-sdk-specification/blob/master/data-format/message-footer.md
    #
    # The public key is the Base64 text of the point of the curve compressed, as section 2.3.3 of SEC 1 version 2.0
    # describes: the byte 2 or 3, for a y that is even or odd, then the 48 bytes of x. The signature is the DER of
    # ECDSA-Sig-Value, the SEQUENCE of the INTEGERs r and s.
    #
    # It verifies through the JDK's java.security on JRuby, see Jdk, and OpenSSL otherwise, see Openssl, chosen as the
    # class loads. A public key or a signature that is not valid raises `IOStreams::Errors::StreamFailure` tagged as
    # `IOStreams::Errors::Corrupt` on both runtimes, rather than the library's exception, since one library is Java's,
    # whose exceptions must not reach a caller.
    class Signature
      autoload :Jdk,     "io_streams/encrypted/signature/jdk"
      autoload :Openssl, "io_streams/encrypted/signature/openssl"

      # The number of bytes of a compressed point of P-384.
      POINT_LENGTH = 49

      # The first byte of a compressed point, which says whether its y is even or odd.
      POINT_PREFIXES = [2, 3].freeze

      # The most bytes of a signature that can verify: the DER of a SEQUENCE of two INTEGERs, r and s, each less than the
      # order of the curve, of 48 bytes, so each of up to 49 bytes with the zero byte that DER puts before a first bit
      # that is set, after its tag and its length, and the tag and the length of the SEQUENCE: 2 + 2 x (2 + 49).
      MAX_LENGTH = 104

      # The ECDSA of this Ruby: the JDK's on JRuby, whose SHA-384 hashes about three times as fast as jruby-openssl's,
      # OpenSSL's otherwise.
      LIBRARY = defined?(JRuby) ? Jdk : Openssl

      # Parameters
      #   public_key: [String]
      #     The public key that the encryption context of the message holds, as its Base64 text.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` when the public key is not the
      # Base64 text of a compressed point of the curve P-384.
      def initialize(public_key)
        @verifier = LIBRARY.verifier(point(public_key)) || raise(invalid(public_key))
      end

      # Hashes the supplied bytes of the message, in the order of the message. Returns self.
      def update(data)
        @verifier.update(data)
        self
      end

      # Returns [IOStreams::Encrypted::Signature::Input] the supplied input of the message, whose reads this signature
      # hashes.
      def input(input)
        Input.new(input, self)
      end

      # Returns nil once the supplied signature verifies, with the public key, over the bytes hashed.
      #
      # Raises [IOStreams::Errors::StreamFailure] tagged as `IOStreams::Errors::Corrupt` when it does not verify,
      # including a signature that is not the DER of an ECDSA signature, such as one that is empty.
      def verify(signature)
        return if @verifier.verify?(signature.b)

        raise(Encrypted.corrupt("The encrypted data was changed or damaged: the signature in its footer does not verify " \
                                "with the public key in its encryption context"))
      end

      def inspect
        "#<#{self.class.name} ECDSA P-384 SHA-384>"
      end

      private

      # Returns [String] the compressed point that the Base64 text holds, as binary, or nil when it does not hold one of
      # its length, which the library then checks is a point of the curve.
      def point(public_key)
        bytes = public_key.unpack1("m0") if public_key.ascii_only?
        bytes if bytes&.bytesize == POINT_LENGTH && POINT_PREFIXES.include?(bytes.getbyte(0))
      rescue ::ArgumentError
        nil
      end

      # Returns [IOStreams::Errors::StreamFailure] the failure for a public key that is not valid. It is cut short,
      # since whoever writes a message chooses it.
      def invalid(public_key)
        Encrypted.corrupt("The public key #{Context::PUBLIC_KEY.inspect} in the encryption context of the encrypted " \
                          "data is not the Base64 text of a compressed point of the curve P-384: " \
                          "#{Encrypted.quote(public_key)}")
      end

      # An input of a signed message, which hands on what it reads once its signature has hashed it, so that the
      # signature covers each byte of the body exactly as it was read, see `IOStreams::Encrypted::Body#open`.
      class Input
        # Parameters
        #   input: [#read]
        #     The IO that holds the message.
        #
        #   signature: [IOStreams::Encrypted::Signature]
        #     The signature of the message.
        def initialize(input, signature)
          @input     = input
          @signature = signature
        end

        # Returns [String] the next bytes of the input, up to the supplied number, as `IO#read` does, or nil at its end.
        def read(length)
          data = @input.read(length)
          @signature.update(data) unless data.nil? || data.empty?
          data
        end
      end
    end
  end
end
