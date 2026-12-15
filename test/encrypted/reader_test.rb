# frozen_string_literal: true

require_relative "../test_helper"
require_relative "messages"

class EncryptedReaderTest < Minitest::Test
  describe IOStreams::Encrypted::Reader do
    # 3 frames of 16 bytes, and the final frame of 2.
    let(:plaintext) { Random.bytes(50) }
    let(:encrypted) { EncryptedMessages.build(plaintext) }
    let(:archive) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "archive-2026", key: IOStreams.generate_key) }

    def read(data, length = 16, **)
      EncryptedMessages.read(data, length, **)
    end

    # Asserts that reading the message raises `IOStreams::Errors::Corrupt`, with the supplied message, having handed on
    # only the supplied plaintext.
    def assert_corrupt(data, handed_on, reason, **)
      plaintext, error = read(data, **)

      assert_kind_of IOStreams::Errors::Corrupt, error
      assert_instance_of IOStreams::Errors::StreamFailure, error
      reason.is_a?(Regexp) ? assert_match(reason, error.message) : assert_equal(reason, error.message)

      assert_equal handed_on, plaintext
    end

    it "reads the plaintext, one frame at a time" do
      assert_equal [plaintext, nil], read(encrypted)
      assert_equal [plaintext, nil], read(encrypted, 1)
      assert_equal [plaintext, nil], read(encrypted, 1000)
    end

    it "reads a message of no plaintext" do
      assert_equal ["".b, nil], read(EncryptedMessages.build(""))
    end

    it "reads a message whose last frame length of plaintext is in its final frame" do
      assert_equal [plaintext.byteslice(0, 32), nil], read(EncryptedMessages.build(plaintext.byteslice(0, 32)))
    end

    it "raises IOError for a read once the block returns" do
      stream = IOStreams.stream(StringIO.new(encrypted)).stream(:encrypted).reader { |io| io }

      assert_raises(IOError) { stream.read }
    end

    describe "keyrings" do
      it "asks every registered keyring without the keyring option" do
        with_keyrings(default: archive, previous: TEST_KEYRING) do
          assert_equal [plaintext, nil], read(encrypted)
        end
      end

      it "asks only the keyrings that the keyring option names" do
        with_keyrings(default: archive, previous: TEST_KEYRING) do
          assert_equal [plaintext, nil], read(encrypted, keyring: :previous)
          assert_equal [plaintext, nil], read(encrypted, keyring: %w[default previous])

          _, error = read(encrypted, keyring: :default)

          assert_kind_of IOStreams::Errors::MissingKey, error
        end
      end

      it "reads with a keyring supplied itself, also when none is registered" do
        with_keyrings({}) do
          assert_equal [plaintext, nil], read(encrypted, keyring: TEST_KEYRING)
        end
      end

      it "reads a message whose data key several keyrings wrap with any one of them alone" do
        both = EncryptedMessages.build(plaintext, keyrings: [archive, TEST_KEYRING])

        [archive, TEST_KEYRING].each do |keyring|
          with_keyrings(default: keyring) do
            assert_equal [plaintext, nil], read(both)
          end
        end
      end

      it "raises ArgumentError without any keyrings registered, before it reads anything" do
        input = StringIO.new(encrypted)
        with_keyrings({}) do
          error = assert_raises(ArgumentError) { IOStreams.stream(input).stream(:encrypted).read }

          assert_includes error.message, "No keyrings are registered"
        end
        assert_equal 0, input.pos
      end

      it "raises MissingKey, naming each key of the message, when no keyring unwraps a data key" do
        with_keyrings(default: archive) do
          _, error = read(EncryptedMessages.build(plaintext, keyrings: [TEST_KEYRING, TEST_KEYRING]))

          assert_kind_of IOStreams::Errors::MissingKey, error
          assert_instance_of IOStreams::Errors::StreamFailure, error
          assert_equal "No keyring unwraps a data key of the encrypted data, which are wrapped with the raw AES key " \
                       "\"test-2026-12\" of namespace \"iostreams-test\", and the raw AES key \"test-2026-12\" of namespace " \
                       "\"iostreams-test\": register a keyring of one of those keys, see IOStreams.register_keyring. A " \
                       "keyring of the same name with other key material, or a wrapped data key that was changed, does " \
                       "not unwrap it either", error.message
        end
      end

      it "raises MissingKey for a keyring of the same namespace and name with other key material" do
        other = IOStreams.keyring(:raw_aes, namespace: "iostreams-test", name: "test-2026-12", key: IOStreams.generate_key)
        _, error = read(encrypted, keyring: other)

        assert_kind_of IOStreams::Errors::MissingKey, error
        assert_includes error.message, "the raw AES key \"test-2026-12\" of namespace \"iostreams-test\""
      end

      describe "a keyring that raises" do
        # A keyring whose key service cannot be reached, so that it raises a failure tagged as `Unavailable`.
        let(:unreachable) do
          keyring = Object.new
          def keyring.wrap(_data_key, _context) = nil

          def keyring.unwrap(_wrapped_keys, _context)
            raise(IOStreams::Errors::Unavailable.tag(IOError.new("The key service cannot be reached")))
          end
          keyring
        end

        it "does not stop a keyring after it from unwrapping a data key, when the failure is tagged with its kind" do
          with_keyrings(unreachable: unreachable, default: TEST_KEYRING) do
            assert_equal [plaintext, nil], read(encrypted, keyring: %i[unreachable default])
            assert_equal [plaintext, nil], read(encrypted)
          end
        end

        it "raises its failure, which the caller can rescue by its kind, when no other keyring unwraps a data key" do
          _, error = with_keyrings(archive: archive, unreachable: unreachable) { read(encrypted) }

          assert_kind_of IOStreams::Errors::Unavailable, error
          assert_instance_of IOError, error
          assert_equal "The key service cannot be reached", error.message
        end

        it "raises the first failure that is tagged with its kind, or the first Unavailable, which a retry can read" do
          refused = Object.new
          def refused.wrap(_data_key, _context) = nil

          def refused.unwrap(_wrapped_keys, _context)
            raise(IOStreams::Errors::MissingKey.tag(IOStreams::Errors::StreamFailure.new("Access denied")))
          end

          _, error = with_keyrings(refused: refused, archive: archive) { read(encrypted) }

          assert_kind_of IOStreams::Errors::MissingKey, error
          assert_equal "Access denied", error.message

          [%i[refused unreachable], %i[unreachable refused]].each do |names|
            _, error = with_keyrings(refused: refused, unreachable: unreachable) { read(encrypted, keyring: names) }

            assert_kind_of IOStreams::Errors::Unavailable, error
            assert_equal "The key service cannot be reached", error.message
          end
        end

        it "raises at once an exception that is not tagged with a kind of failure" do
          broken = Object.new
          def broken.wrap(_data_key, _context) = nil
          def broken.unwrap(_wrapped_keys, _context) = raise(NoMethodError, "undefined method 'decrypt'")

          _, error = with_keyrings(broken: broken, default: TEST_KEYRING) { read(encrypted) }

          assert_instance_of NoMethodError, error
        end
      end

      it "raises Corrupt for a data key of another length, which a keyring unwrapped" do
        keyring = Object.new
        def keyring.wrap(_data_key, _context) = nil
        def keyring.unwrap(_wrapped_keys, _context) = Random.bytes(16)

        assert_corrupt(encrypted, "".b, "The data key of the encrypted data is 16 bytes, not the 32 of its algorithm suite",
                       keyring: keyring)
      end
    end

    describe "tampering" do
      let(:header_length) { EncryptedMessages.header_length(encrypted) }
      let(:frames) { (1..3).map { |sequence| EncryptedMessages.frame_offset(encrypted, sequence, 16) } }
      let(:final) { EncryptedMessages.frame_offset(encrypted, 4, 16) }

      it "raises Corrupt for a changed byte in the header, before any plaintext" do
        # The message ID, which derives the frame key and the commitment.
        assert_corrupt(EncryptedMessages.flip(encrypted, 3), "".b, /the key commitment in its header is not the one/)
        # The frame length.
        assert_corrupt(EncryptedMessages.flip(encrypted, header_length - 16 - 32 - 1), "".b, /authentication tag/)
        # The commitment.
        assert_corrupt(EncryptedMessages.flip(encrypted, header_length - 16 - 1), "".b, /key commitment/)
        # The tag of the header.
        assert_corrupt(EncryptedMessages.flip(encrypted, header_length - 1), "".b, /authentication tag does not verify/)
      end

      it "raises Corrupt for a changed byte in a wrapped data key that the data key was not unwrapped from" do
        both    = EncryptedMessages.build(plaintext, keyrings: [archive, TEST_KEYRING])
        # The last byte of the ciphertext of the first wrapped data key, archive's.
        wrapped = EncryptedMessages.header(both).wrapped_keys.first
        offset  = both.index(wrapped.ciphertext) + wrapped.ciphertext.bytesize - 1

        assert_corrupt(EncryptedMessages.flip(both, offset), "".b, /authentication tag does not verify/, keyring: TEST_KEYRING)
      end

      it "raises MissingKey for a changed byte in the only wrapped data key, which no keyring can tell from another key" do
        wrapped = EncryptedMessages.header(encrypted).wrapped_keys.first
        changed = EncryptedMessages.flip(encrypted, encrypted.index(wrapped.ciphertext))
        handed_on, error = read(changed)

        assert_kind_of IOStreams::Errors::MissingKey, error
        assert_equal "".b, handed_on
      end

      it "raises Corrupt for a changed byte in a frame, before its plaintext" do
        # The ciphertext of frame 2, then its tag.
        assert_corrupt(EncryptedMessages.flip(encrypted, frames[1] + 20), plaintext.byteslice(0, 16), /authentication tag/)
        assert_corrupt(EncryptedMessages.flip(encrypted, frames[2] - 1), plaintext.byteslice(0, 16), /authentication tag/)
      end

      it "raises Corrupt for a changed byte in the final frame, before its plaintext" do
        assert_corrupt(EncryptedMessages.flip(encrypted, encrypted.bytesize - 3), plaintext.byteslice(0, 48), /authentication tag/)
      end

      it "raises Corrupt for a changed IV or sequence number of a frame" do
        assert_corrupt(EncryptedMessages.flip(encrypted, frames[1] + 15), plaintext.byteslice(0, 16),
                       "The IV of frame 2 of the encrypted data is not the one of its sequence number: the frame was changed")
        assert_corrupt(EncryptedMessages.flip(encrypted, frames[1] + 3), plaintext.byteslice(0, 16),
                       "The encrypted data holds a frame numbered 3 where frame 2 belongs: its frames were moved, removed " \
                       "or changed")
      end

      it "raises Corrupt for a final frame longer than the frame length" do
        changed = encrypted.dup
        changed[final + 20, 4] = [17].pack("N")

        assert_corrupt(changed, plaintext.byteslice(0, 48),
                       "The final frame of the encrypted data holds 17 bytes, more than its frame length of 16")
      end

      it "raises Corrupt for a frame that is the final frame of another length" do
        changed = encrypted.dup
        changed[final + 20, 4] = [1].pack("N")

        assert_corrupt(changed, plaintext.byteslice(0, 48), /authentication tag/)
      end

      it "raises Corrupt when the final frame is removed, once the frames before it are handed on" do
        assert_corrupt(encrypted.byteslice(0, final), plaintext.byteslice(0, 48),
                       "The encrypted data ends after frames 1 to 3, without its final frame: it was cut short")
        assert_corrupt(encrypted.byteslice(0, header_length), "".b,
                       "The encrypted data ends after its header, without its final frame: it was cut short")
      end

      it "raises Corrupt for data cut short within a frame" do
        assert_corrupt(encrypted.byteslice(0, frames[1] + 20), plaintext.byteslice(0, 16),
                       "The encrypted data ends within frame 2")
        assert_corrupt(encrypted.byteslice(0, frames[1] + 10), plaintext.byteslice(0, 16),
                       "The encrypted data ends within the IV of frame 2")
        assert_corrupt(encrypted.byteslice(0, frames[1] + 2), plaintext.byteslice(0, 16),
                       "The encrypted data ends within the sequence number of frame 2")
        assert_corrupt(encrypted.byteslice(0, encrypted.bytesize - 1), plaintext.byteslice(0, 48),
                       "The encrypted data ends within the final frame 4")
      end

      it "raises Corrupt for a byte appended after the final frame, before the plaintext of the final frame" do
        assert_corrupt("#{encrypted}\x00".b, plaintext.byteslice(0, 48), "The encrypted data holds more data after its final frame")
        assert_corrupt(encrypted + encrypted, plaintext.byteslice(0, 48), "The encrypted data holds more data after its final frame")
      end

      it "raises Corrupt for two frames swapped, or a frame removed, before any plaintext of the frames after them" do
        frame = EncryptedMessages::FRAME_OVERHEAD + 16
        swapped = encrypted.byteslice(0, frames[0]) + encrypted.byteslice(frames[1], frame) +
                  encrypted.byteslice(frames[0], frame) + encrypted.byteslice(frames[2]..)
        removed = encrypted.byteslice(0, frames[1]) + encrypted.byteslice(frames[2]..)

        assert_corrupt(swapped, "".b, /holds a frame numbered 2 where frame 1 belongs/)
        assert_corrupt(removed, plaintext.byteslice(0, 16), /holds a frame numbered 3 where frame 2 belongs/)
      end

      it "raises Corrupt for a frame of another message under the same key" do
        other   = EncryptedMessages.build(plaintext)
        offset  = EncryptedMessages.frame_offset(other, 2, 16)
        changed = encrypted.byteslice(0, frames[1]) + other.byteslice(offset, frames[2] - frames[1]) + encrypted.byteslice(frames[2]..)

        assert_corrupt(changed, plaintext.byteslice(0, 16), /authentication tag/)
      end
    end

    describe "a message that IOStreams does not read" do
      it "raises Corrupt for a signed message, naming its suite and the unsigned suite to write instead" do
        signed = EncryptedMessages.build(plaintext, suite: IOStreams::Encrypted::Suite::COMMIT_KEY_ECDSA_P384)

        assert_corrupt(signed, "".b,
                       "The encrypted data is signed, with the algorithm suite 0x0578 " \
                       "(AES_256_GCM_HKDF_SHA512_COMMIT_KEY_ECDSA_P384), which IOStreams does not read: have its writer use " \
                       "the unsigned suite 0x0478 (AES_256_GCM_HKDF_SHA512_COMMIT_KEY), such as with " \
                       "`--algorithm AES_256_GCM_HKDF_SHA512_COMMIT_KEY` in the AWS Encryption CLI")
      end

      it "raises Corrupt for more than 16 wrapped data keys, before it reads any of them" do
        keyrings = Array.new(17) { TEST_KEYRING }

        assert_corrupt(EncryptedMessages.build(plaintext, keyrings: keyrings), "".b,
                       "The header of the encrypted data holds 17 wrapped data keys, more than the 16 that are read")
        assert_equal [plaintext, nil], read(EncryptedMessages.build(plaintext, keyrings: keyrings.first(16)))
      end

      it "raises Corrupt for a frame length over 16 MiB, before it reads any frame" do
        long = EncryptedMessages.build(plaintext, frame_length: (16 * 1024 * 1024) + 1)

        assert_corrupt(long, "".b, "The frame length in the header of the encrypted data is 16777217 bytes, more than the " \
                                   "16777216, 16 MiB, that IOStreams reads")
        assert_equal [plaintext, nil], read(EncryptedMessages.build(plaintext, frame_length: 16 * 1024 * 1024))
      end

      it "raises Corrupt for empty data, or data that is not encrypted" do
        assert_corrupt("", "".b, "The encrypted data is empty")
        assert_corrupt("id,name\n1,Jack\n", "".b, "The data is not encrypted data: its first byte, 0x69, is not a version")
      end
    end

    describe "context" do
      let(:encrypted) { EncryptedMessages.build(plaintext, context: {"tenant" => "42", "purpose" => "export"}) }

      it "reads a message whose encryption context holds every pair that it requires" do
        assert_equal [plaintext, nil], read(encrypted, context: {"tenant" => "42"})
        assert_equal [plaintext, nil], read(encrypted, context: {"purpose" => "export", "tenant" => "42"})
        assert_equal [plaintext, nil], read(encrypted, context: {})
      end

      it "raises Corrupt for an encryption context that lacks a pair that it requires before any keyring is asked" do
        asked   = []
        keyring = Object.new
        keyring.define_singleton_method(:wrap) { |data_key, context| TEST_KEYRING.wrap(data_key, context) }
        keyring.define_singleton_method(:unwrap) do |wrapped_keys, context|
          asked << context.to_h
          TEST_KEYRING.unwrap(wrapped_keys, context)
        end

        assert_corrupt(encrypted, "".b, /where reading requires "tenant" => "43"\z/, keyring: keyring, context: {"tenant" => "43"})
        assert_empty asked
        assert_equal [plaintext, nil], read(encrypted, keyring: keyring, context: {"tenant" => "42"})
        assert_equal [{"purpose" => "export", "tenant" => "42"}], asked
      end

      it "never reads a message whose encryption context was changed to hold a pair that it requires" do
        # A keyring that does not bind the context to the wrapped data key, as a raw AES keyring does.
        unbound = Object.new
        def unbound.wrap(data_key, _context) = TEST_KEYRING.wrap(data_key, IOStreams::Encrypted::Context.new)
        def unbound.unwrap(wrapped_keys, _context) = TEST_KEYRING.unwrap(wrapped_keys, IOStreams::Encrypted::Context.new)

        [TEST_KEYRING, unbound].each do |keyring|
          message = EncryptedMessages.build(plaintext, keyrings: [keyring], context: {"tenant" => "42"})
          serial  = EncryptedMessages.header(message).context.serialize
          changed = message.sub(serial, serial.sub("42", "43"))

          refute_equal message, changed
          handed_on, error = read(changed, keyring: keyring, context: {"tenant" => "43"})

          assert_equal "".b, handed_on
          if keyring == TEST_KEYRING
            # The raw AES keyring authenticates the context with the wrapped data key, so its key does not unwrap it.
            assert_kind_of IOStreams::Errors::MissingKey, error
          else
            assert_corrupt(changed, "".b, "The encrypted data was changed or damaged: its authentication tag does not verify",
                           keyring: keyring, context: {"tenant" => "43"})
          end
        end
      end

      it "cuts short a long value of the encryption context in the message of a pair that differs" do
        long = EncryptedMessages.build(plaintext, context: {"tenant" => "x" * 300})

        assert_corrupt(long, "".b, "The encryption context of the encrypted data holds \"tenant\" => " \
                                   "#{('x' * 100).inspect}..., where reading requires \"tenant\" => \"42\"",
                       context: {"tenant" => "42"})
      end

      it "raises Corrupt, naming the pair, for an encryption context that lacks a pair that it requires" do
        assert_corrupt(encrypted, "".b, "The encryption context of the encrypted data lacks the key \"date\", where " \
                                        "reading requires \"date\" => \"2026-12-14\"", context: {"date" => "2026-12-14"})
        assert_corrupt(encrypted, "".b, "The encryption context of the encrypted data holds \"tenant\" => \"42\", where " \
                                        "reading requires \"tenant\" => \"43\"", context: {"tenant" => "43"})
      end

      it "raises ArgumentError for a context that is not a Hash of Strings, before it reads anything" do
        error = assert_raises(ArgumentError) { IOStreams.stream(StringIO.new(encrypted)).stream(:encrypted, context: {tenant: 42}).read }

        assert_includes error.message, "must be a String"
      end
    end
  end
end
