# frozen_string_literal: true

require "securerandom"
require "stringio"

# Builds `.encrypted` messages with header fields that the writer never writes, such as a signed suite, more wrapped
# data keys than a reader reads, or a longer frame length, and finds the parts of a message, so that a test can change
# one of them.
module EncryptedMessages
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
