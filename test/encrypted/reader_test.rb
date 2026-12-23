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

    describe "a signed message" do
      let(:signing_key) { EncryptedMessages.new_signing_key }
      let(:signed) { EncryptedMessages.signed(plaintext, signing_key: signing_key) }
      let(:body_end) { EncryptedMessages.body_end(signed) }
      let(:final) { EncryptedMessages.frame_offset(signed, 4, 16) }

      # A keyring that records the encryption context of each message that it is asked to unwrap a data key of.
      def recording(asked)
        keyring = Object.new
        keyring.define_singleton_method(:wrap) { |data_key, context| TEST_KEYRING.wrap(data_key, context) }
        keyring.define_singleton_method(:unwrap) do |wrapped_keys, context|
          asked << context.to_h
          TEST_KEYRING.unwrap(wrapped_keys, context)
        end
        keyring
      end

      it "reads the plaintext, once the signature in its footer verifies" do
        assert_equal [plaintext, nil], read(signed)
        assert_equal [plaintext, nil], read(signed, 1)
        assert_equal [plaintext, nil], read(signed, 1000)
        assert_equal ["".b, nil], read(EncryptedMessages.signed(""))
        assert_equal [plaintext.byteslice(0, 32), nil], read(EncryptedMessages.signed(plaintext.byteslice(0, 32)))
      end

      it "reads a message whose encryption context holds other pairs beside the public key" do
        message = EncryptedMessages.signed(plaintext, context: {"tenant" => "42", "zone" => "a"})

        assert_equal [plaintext, nil], read(message, context: {"tenant" => "42"})
        assert_equal [plaintext, nil], read(message, keyring: TEST_KEYRING, context: {"zone" => "a"})
      end

      it "reads a signature as long as a DER of P-384 can be" do
        # A signature whose r and s each start with a byte of 0x80 or more takes 2 more bytes than one of 103.
        messages = Array.new(40) { EncryptedMessages.signed(plaintext, signing_key: signing_key) }
        messages.uniq! { |message| message.bytesize - EncryptedMessages.body_end(message) }

        assert_operator messages.size, :>, 1
        messages.each { |message| assert_equal [plaintext, nil], read(message) }
      end

      it "checks that a public key that reading requires is the one of the message" do
        public_key = EncryptedMessages.public_key_of(signing_key)

        assert_equal [plaintext, nil], read(signed, context: {"aws-crypto-public-key" => public_key})
        assert_corrupt(signed, "".b, /holds "aws-crypto-public-key" => .*, where reading requires "aws-crypto-public-key"/,
                       context: {"aws-crypto-public-key" => EncryptedMessages.public_key_of(EncryptedMessages.new_signing_key)})
        assert_corrupt(encrypted, "".b, /lacks the key "aws-crypto-public-key"/, context: {"aws-crypto-public-key" => public_key})
      end

      it "raises Corrupt for a changed byte in the header, before any plaintext" do
        header_length = EncryptedMessages.header_length(signed)

        assert_corrupt(EncryptedMessages.flip(signed, 3), "".b, /the key commitment in its header is not the one/)
        assert_corrupt(EncryptedMessages.flip(signed, header_length - 1), "".b, /authentication tag does not verify/)
      end

      it "raises Corrupt for a changed byte in a frame or the final frame, before its plaintext" do
        frame = EncryptedMessages.frame_offset(signed, 2, 16)

        assert_corrupt(EncryptedMessages.flip(signed, frame + 20), plaintext.byteslice(0, 16), /authentication tag/)
        assert_corrupt(EncryptedMessages.flip(signed, body_end - 3), plaintext.byteslice(0, 48), /authentication tag/)
      end

      it "raises Corrupt for a changed byte in the signature, before the plaintext of the final frame" do
        reason = "The encrypted data was changed or damaged: the signature in its footer does not verify with the public " \
                 "key in its encryption context"

        [body_end + 2, body_end + 10, signed.bytesize - 1].each do |offset|
          assert_corrupt(EncryptedMessages.flip(signed, offset), plaintext.byteslice(0, 48), reason)
        end
      end

      it "raises Corrupt for a signature that is not the DER of one, or that signs another message" do
        reason = /the signature in its footer does not verify/
        other  = EncryptedMessages.signed(plaintext, signing_key: signing_key)

        ["".b, "\x30\x00".b, Random.bytes(103), signing_key.sign("SHA384", "other data")].each do |signature|
          assert_corrupt(EncryptedMessages.signed(plaintext, signing_key: signing_key, signature: signature),
                         plaintext.byteslice(0, 48), reason)
        end
        assert_corrupt(signed.byteslice(0, body_end) + other.byteslice(EncryptedMessages.body_end(other)..),
                       plaintext.byteslice(0, 48), reason)
      end

      it "raises Corrupt for a signature over the body, or the header, alone" do
        message = EncryptedMessages.signed(plaintext, signing_key: signing_key)
        header  = EncryptedMessages.header_length(message)
        body    = EncryptedMessages.body_end(message)

        [message.byteslice(header...body), message.byteslice(0, header)].each do |part|
          changed = message.byteslice(0, body) + EncryptedMessages.footer(signing_key.sign("SHA384", part))

          assert_corrupt(changed, plaintext.byteslice(0, 48), /the signature in its footer does not verify/)
        end
      end

      it "raises Corrupt for a changed length of the signature" do
        length = signed.getbyte(body_end + 1)
        longer = signed.dup.tap { |message| message.setbyte(body_end + 1, length + 1) }
        shorter = signed.dup.tap { |message| message.setbyte(body_end + 1, length - 1) }

        assert_corrupt(longer, plaintext.byteslice(0, 48), "The encrypted data ends within the signature in its footer")
        assert_corrupt(shorter, plaintext.byteslice(0, 48), /the signature in its footer does not verify/)
      end

      it "raises Corrupt when the footer is removed or cut short, before the plaintext of the final frame" do
        assert_corrupt(signed.byteslice(0, body_end), plaintext.byteslice(0, 48),
                       "The encrypted data ends after its final frame, without the footer that holds its signature: it " \
                       "was cut short")
        assert_corrupt(signed.byteslice(0, body_end + 1), plaintext.byteslice(0, 48),
                       "The encrypted data ends within the length of the signature in its footer")
        assert_corrupt(signed.byteslice(0, signed.bytesize - 1), plaintext.byteslice(0, 48),
                       "The encrypted data ends within the signature in its footer")
      end

      it "raises Corrupt when the final frame is removed, once the frames before it are handed on" do
        assert_corrupt(signed.byteslice(0, final), plaintext.byteslice(0, 48),
                       "The encrypted data ends after frames 1 to 3, without its final frame: it was cut short")
      end

      it "raises Corrupt for a byte after the footer, before the plaintext of the final frame" do
        assert_corrupt("#{signed}\x00".b, plaintext.byteslice(0, 48), "The encrypted data holds more data after its footer")
        assert_corrupt(signed + signed, plaintext.byteslice(0, 48), "The encrypted data holds more data after its footer")
      end

      it "raises Corrupt for an encryption context without a public key, before any keyring is asked" do
        asked = []

        assert_corrupt(EncryptedMessages.signed(plaintext, public_key: nil), "".b,
                       "The encrypted data is signed, with the algorithm suite 0x0578 " \
                       "(AES_256_GCM_HKDF_SHA512_COMMIT_KEY_ECDSA_P384), but its encryption context lacks the public key " \
                       "\"aws-crypto-public-key\" that verifies its signature", keyring: recording(asked))
        assert_empty asked
      end

      it "raises Corrupt for a public key that is not a compressed point of P-384, before any keyring is asked" do
        asked      = []
        compressed = EncryptedMessages.public_key_of(signing_key).unpack1("m0")
        other      = OpenSSL::PKey::EC.generate("prime256v1").public_key.to_octet_string(:uncompressed)
        # x of 48 bytes of 0xFF is more than the prime of the curve, and x of 1 is not that of a point of it.
        not_valid  = ["not Base64!", "", [signing_key.public_key.to_octet_string(:uncompressed)].pack("m0"),
                      ["\x02#{other.byteslice(1, 32)}".b].pack("m0"), ["\x02#{"\xFF" * 48}".b].pack("m0"),
                      ["\x03#{"\x00" * 47}\x01".b].pack("m0"), ["\x04#{compressed.byteslice(1..)}".b].pack("m0"),
                      [compressed].pack("m")]
        not_valid.each do |public_key|
          message = EncryptedMessages.signed(plaintext, signing_key: signing_key, public_key: public_key)

          assert_corrupt(message, "".b, "The public key \"aws-crypto-public-key\" in the encryption context of the " \
                                        "encrypted data is not the Base64 text of a compressed point of the curve " \
                                        "P-384: #{IOStreams::Encrypted.quote(public_key)}", keyring: recording(asked))
        end
        assert_empty asked
      end

      it "raises Corrupt for a public key of another signing key, once the signature does not verify" do
        other = EncryptedMessages.public_key_of(EncryptedMessages.new_signing_key)

        assert_corrupt(EncryptedMessages.signed(plaintext, signing_key: signing_key, public_key: other),
                       plaintext.byteslice(0, 48), /the signature in its footer does not verify/)
      end

      it "never reads a message whose public key was changed in its encryption context" do
        other = EncryptedMessages.public_key_of(EncryptedMessages.new_signing_key)
        # A keyring that does not bind the context to the wrapped data key, as a raw AES keyring does.
        unbound = Object.new
        def unbound.wrap(data_key, _context) = TEST_KEYRING.wrap(data_key, IOStreams::Encrypted::Context.new)
        def unbound.unwrap(wrapped_keys, _context) = TEST_KEYRING.unwrap(wrapped_keys, IOStreams::Encrypted::Context.new)

        [TEST_KEYRING, unbound].each do |keyring|
          message = EncryptedMessages.signed(plaintext, keyrings: [keyring])
          changed = message.sub(EncryptedMessages.header(message).context.public_key, other)

          refute_equal message, changed
          handed_on, error = read(changed, keyring: keyring)

          assert_equal "".b, handed_on
          if keyring == TEST_KEYRING
            # The raw AES keyring authenticates the context with the wrapped data key, so its key does not unwrap it.
            assert_kind_of IOStreams::Errors::MissingKey, error
          else
            assert_corrupt(changed, "".b, /authentication tag does not verify/, keyring: keyring)
          end
        end
      end

      it "raises Corrupt for an unsigned message whose encryption context holds a public key, before any keyring is asked" do
        asked   = []
        message = EncryptedMessages.build(plaintext, context: {"aws-crypto-public-key" => EncryptedMessages.public_key_of(signing_key)})

        assert_corrupt(message, "".b, "The encryption context of the encrypted data holds the public key " \
                                      "\"aws-crypto-public-key\" of a signature, but its algorithm suite 0x0478 " \
                                      "(AES_256_GCM_HKDF_SHA512_COMMIT_KEY) does not sign", keyring: recording(asked))
        assert_empty asked
      end

      it "raises Corrupt for a signed message without its footer that holds a frame after its final frame" do
        unsigned = EncryptedMessages.build(plaintext)

        assert_corrupt(signed.byteslice(0, body_end) + unsigned.byteslice(EncryptedMessages.frame_offset(unsigned, 2, 16), 48),
                       plaintext.byteslice(0, 48), /the signature in its footer does not verify|ends within the signature/)
      end
    end

    describe "a message that IOStreams does not read" do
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
