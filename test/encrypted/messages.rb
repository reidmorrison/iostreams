# frozen_string_literal: true

require "openssl"
require "securerandom"
require "stringio"

# Builds `.encrypted` messages with header fields that the writer never writes, such as a signed suite, more wrapped
# data keys than a reader reads, or a longer frame length, and finds the parts of a message, so that a test can change
# one of them.
module EncryptedMessages
  # The suite that signs each message.
  SIGNED = IOStreams::Encrypted::Suite::COMMIT_KEY_ECDSA_P384

  # The bytes of a frame other than its plaintext: its sequence number, IV and tag.
  FRAME_OVERHEAD = 4 + 12 + 16

  # The bytes of the final frame other than its plaintext: its end marker, sequence number, IV, length and tag.
  FINAL_FRAME_OVERHEAD = 4 + 4 + 12 + 4 + 16

  # Returns [String] a message of the plaintext, with the supplied header fields, as the writer seals one: a frame of
  # each frame length of the plaintext, and the final frame with the rest.
  def self.build(plaintext, suite: IOStreams::Encrypted::Suite::COMMIT_KEY, frame_length: 16, keyrings: [TEST_KEYRING],
                 context: {}, wrapped_keys: nil)
    data_key   = SecureRandom.random_bytes(32)
    message_id = SecureRandom.random_bytes(32)
    context    = IOStreams::Encrypted::Context.new(context)
    keys       = suite.derive(data_key, message_id)
    header     = IOStreams::Encrypted::Header.new(
      suite: suite, message_id: message_id, context: context, frame_length: frame_length, commitment: keys.commitment,
      wrapped_keys: wrapped_keys || keyrings.map { |keyring| keyring.wrap(data_key, context) }
    )
    body    = IOStreams::Encrypted::Body.new(keys.frame_key, message_id, frame_length)
    message = header.seal(keys.frame_key)
    rest    = plaintext.b
    while rest.bytesize > frame_length
      message << body.seal(rest.byteslice(0, frame_length))
      rest = rest.byteslice(frame_length..)
    end
    message << body.seal_final(rest)
  end

  # Returns [String] a message of the plaintext in the signed suite, see .build, with the Base64 text of the public key
  # of the signing key in its encryption context, followed by the footer that holds the signature, made with the
  # signing key, over the header and the body. OpenSSL signs on every Ruby, also on JRuby, which verifies with the JDK.
  #
  # Parameters
  #   signing_key: [OpenSSL::PKey::EC]
  #     The private key of P-384 that signs the message.
  #     Default: a new one
  #
  #   public_key: [String]
  #     The public key that the encryption context holds, or nil for none.
  #     Default: the Base64 text of the compressed point of the public key of the signing key
  #
  #   signature: [String]
  #     The signature that the footer holds.
  #     Default: the signature of the message, made with the signing key
  def self.signed(plaintext, signing_key: new_signing_key, public_key: public_key_of(signing_key), signature: nil,
                  context: {}, **)
    pairs   = public_key.nil? ? context : context.merge(IOStreams::Encrypted::Context::PUBLIC_KEY => public_key)
    message = build(plaintext, suite: SIGNED, context: pairs, **)
    message << footer(signature || signing_key.sign("SHA384", message))
  end

  # Returns [OpenSSL::PKey::EC] a new private key of P-384.
  def self.new_signing_key
    OpenSSL::PKey::EC.generate("secp384r1")
  end

  # Returns [String] the Base64 text of the compressed point of the public key of the supplied key, as the encryption
  # context of a signed message holds it: the byte 2 or 3 for a y that is even or odd, then x. It is built from the
  # uncompressed point, since jruby-openssl 0.19.6 writes x of a compressed point without its leading zero bytes, or
  # with a zero byte before a first byte of 0x80 or more.
  def self.public_key_of(key)
    point = key.public_key.to_octet_string(:uncompressed)
    [[point.getbyte(-1).odd? ? 3 : 2].pack("C") + point.byteslice(1, 48)].pack("m0")
  end

  # Returns [String] the footer of the supplied signature: its length in 2 bytes, then the signature.
  def self.footer(signature)
    [signature.bytesize].pack("n") + signature.b
  end

  # Returns [Integer] the offset at which the body of the message ends, where the footer of a signed message starts,
  # found by reading the frames of the supplied frame length.
  def self.body_end(message, frame_length = 16)
    offset = header_length(message)
    offset += FRAME_OVERHEAD + frame_length while message.byteslice(offset, 4).unpack1("N") != 0xFFFF_FFFF
    offset + FINAL_FRAME_OVERHEAD + message.byteslice(offset + 20, 4).unpack1("N")
  end

  # Returns [Integer] the number of bytes of the header of the message, with its tag.
  def self.header_length(message)
    io = StringIO.new(message)
    IOStreams::Encrypted::Header.read(io)
    io.pos
  end

  # Returns [IOStreams::Encrypted::Header] the header of the message.
  def self.header(message)
    IOStreams::Encrypted::Header.read(StringIO.new(message))
  end

  # Returns [Integer] the offset of the frame of the supplied sequence number, from 1, in a message of the supplied
  # frame length.
  def self.frame_offset(message, sequence, frame_length)
    header_length(message) + ((sequence - 1) * (FRAME_OVERHEAD + frame_length))
  end

  # Returns [String] a copy of the message with the byte at the offset changed.
  def self.flip(message, offset)
    changed = message.dup
    changed.setbyte(offset, changed.getbyte(offset) ^ 0x01)
    changed
  end

  # Returns [Array(String, Exception)] the plaintext that reading the message handed on, in reads of the supplied
  # length, and the exception that reading raised, or nil.
  def self.read(message, length = 16, **options)
    handed_on = String.new(encoding: Encoding::BINARY)
    IOStreams.stream(StringIO.new(message)).stream(:encrypted, **options).reader do |io|
      while (data = io.read(length))
        handed_on << data
      end
    end
    [handed_on, nil]
  rescue StandardError => e
    [handed_on, e]
  end
end
