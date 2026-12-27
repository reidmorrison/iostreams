# frozen_string_literal: true

require_relative "../test_helper"
require_relative "messages"

# Reading a range of the plaintext of an `.encrypted` file, see `IOStreams::Encrypted::Reader.open_ranges`.
class EncryptedRangeTest < Minitest::Test
  # The bytes of a message, read by ranges, which notes each range asked of it, see `IOStreams::RangeSource`.
  class RecordingSource
    include IOStreams::RangeSource

    attr_reader :ranges

    def initialize(data)
      @ranges = []
      @source = IOStreams::IORanges.new(StringIO.new(data))
    end

    def size
      @source.size
    end

    def reader(range, &)
      @ranges << range.to_s
      @source.reader(range, &)
    end
  end

  # Returns [String] the plaintext of the range of the message, read through the `.encrypted` stream of an IO.
  def self.read_range(message, range, **)
    IOStreams.stream(StringIO.new(message)).stream(:encrypted, **).read(range: range)
  end

  describe IOStreams::Encrypted::Reader do
    # 3 frames of 16 bytes, and the final frame of 2.
    let(:plaintext) { Random.new(42).bytes(50) }
    let(:encrypted) { EncryptedMessages.build(plaintext) }
    let(:header_length) { EncryptedMessages.header_length(encrypted) }

    def read_range(message, range, **)
      EncryptedRangeTest.read_range(message, range, **)
    end

    # Returns [Array(String, Array<String>)] the plaintext of the range of the message, and the ranges of its bytes that
    # reading it asked for, as exclusive Ruby Ranges.
    def recorded(message, range, **)
      source = RecordingSource.new(message)
      data   = IOStreams::Encrypted::Reader.open_ranges(source, **) { |ranges| ranges.read(IOStreams::ByteRange.from(range)) }
      [data, source.ranges]
    end

    # Returns [String] the range of the stored bytes of frames `first` to `last` that a range asks for, see
    # `IOStreams::Encrypted::Reader::Ranges#reader`, of frames of 16 bytes.
    def frames_range(first, last)
      "#{header_length + ((first - 1) * 48)}...#{header_length + ((last - 1) * 48) + 16 + 40}"
    end

    # Returns [String] the key of the frames of a message whose data key the test keyring wraps.
    def frame_key_of(message)
      header = EncryptedMessages.header(message)
      header.frame_key(TEST_KEYRING.unwrap(header.wrapped_keys, header.context))
    end

    # Asserts that reading the range raises `IOStreams::Errors::Corrupt` with the supplied message.
    def assert_corrupt(message, range, reason, **)
      error = assert_raises(IOStreams::Errors::Corrupt) { read_range(message, range, **) }

      assert_instance_of IOStreams::Errors::StreamFailure, error
      reason.is_a?(Regexp) ? assert_match(reason, error.message) : assert_equal(reason, error.message)
    end

    it "is a format that reads ranges of its data" do
      assert_predicate IOStreams::Encrypted, :reads_ranges?
    end

    describe "where a range starts and ends" do
      {
        "at the start"                                => 0..3,
        "within one frame"                            => 18..21,
        "across frames"                               => 10..40,
        "of one whole frame, ending at its end"       => 16...32,
        "of the frames before the final frame"        => 0...48,
        "of the final frame"                          => 48..49,
        "of the last byte"                            => 49..49,
        "across the final frame"                      => 40..49,
        "of every byte"                               => 0..49,
        "that runs past the end, reading what exists" => 45..100,
        "endless, from the start"                     => 0..,
        "endless, within the final frame"             => 49..,
        "endless, within a frame"                     => 20..
      }.each_pair do |name, range|
        it "reads the plaintext of a range #{name}" do
          assert_equal plaintext.byteslice(range), read_range(encrypted, range)
        end
      end

      it "reads no bytes of a range that starts at or after the end, or of no bytes" do
        assert_equal "".b, read_range(encrypted, 50..)
        assert_equal "".b, read_range(encrypted, 50..60)
        assert_equal "".b, read_range(encrypted, 100..)
        assert_equal "".b, read_range(encrypted, 20...20)
      end

      it "reads binary bytes" do
        text = EncryptedMessages.build("café".encode("UTF-8"))

        assert_equal "caf\xC3".b, read_range(text, 0..3)
        assert_equal Encoding::BINARY, read_range(text, 0..3).encoding
      end

      it "reads no bytes of a message of no plaintext" do
        empty = EncryptedMessages.build("")

        assert_equal "".b, read_range(empty, 0..9)
        assert_equal "".b, read_range(empty, 0..)
        assert_equal "".b, read_range(empty, 5..)
      end

      it "reads a message of exactly one frame, which its final frame holds" do
        one = EncryptedMessages.build(plaintext.byteslice(0, 16))

        assert_equal plaintext.byteslice(0, 16), read_range(one, 0..)
        assert_equal plaintext.byteslice(3, 10), read_range(one, 3...13)
        assert_equal plaintext.byteslice(15, 1), read_range(one, 15..30)
        assert_equal "".b, read_range(one, 16..)
      end

      it "reads a message whose last frame length of plaintext is in its final frame" do
        two = EncryptedMessages.build(plaintext.byteslice(0, 32))

        assert_equal plaintext.byteslice(16, 16), read_range(two, 16..)
        assert_equal plaintext.byteslice(30, 2), read_range(two, 30..40)
      end

      it "reads the same bytes as a whole read, for every range, with frames of any length" do
        [1, 7, 16].each do |frame_length|
          [0, 1, frame_length, frame_length + 1, (3 * frame_length) + 5].uniq.each do |size|
            data    = Random.new(size).bytes(size)
            message = EncryptedMessages.build(data, frame_length: frame_length)

            (0..(size + 2)).each do |first|
              assert_equal data.byteslice(first..).to_s.b, read_range(message, first..)
              (first..(size + 3)).each do |stop|
                assert_equal data.byteslice(first...stop).to_s.b, read_range(message, first...stop),
                             "Frames of #{frame_length} bytes, a plaintext of #{size}, the range #{first}...#{stop}"
              end
            end
          end
        end
      end
    end

    describe "#reader" do
      it "streams the plaintext of a range a frame at a time, as an IO" do
        result = IOStreams.stream(StringIO.new(encrypted)).stream(:encrypted).reader(range: 10..) do |io|
          [io.read(3), io.read(20), io.read, io.eof?, io.read(1)]
        end

        assert_equal [plaintext.byteslice(10, 3), plaintext.byteslice(13, 20), plaintext.byteslice(33..), true, nil], result
      end
    end

    describe "the bytes that it reads" do
      it "reads the header, then only the frames that cover the range, each with one range of the bytes" do
        assert_equal [plaintext.byteslice(18..21), ["0...4096", frames_range(2, 2)]], recorded(encrypted, 18..21)
        assert_equal [plaintext.byteslice(10..40), ["0...4096", frames_range(1, 3)]], recorded(encrypted, 10..40)
        assert_equal [plaintext.byteslice(0...48), ["0...4096", frames_range(1, 3)]], recorded(encrypted, 0...48)
        assert_equal [plaintext.byteslice(48..), ["0...4096", frames_range(4, 4)]], recorded(encrypted, 48..)
        assert_equal [plaintext.byteslice(45..), ["0...4096", frames_range(3, 4)]], recorded(encrypted, 45..100)
      end

      it "reads the final frame for a range that starts at or after the end, which proves where the plaintext ends" do
        assert_equal ["".b, ["0...4096", frames_range(4, 4)]], recorded(encrypted, 50..)
        assert_equal ["".b, ["0...4096", frames_range(4, 4)]], recorded(encrypted, 60..70)
      end

      it "reads only the header for a range of no bytes" do
        assert_equal ["".b, ["0...4096"]], recorded(encrypted, 4...4)
      end

      it "reads through an empty final frame for a range that runs to the end" do
        full  = EncryptedMessages.build(plaintext.byteslice(0, 32))
        # The writer puts the last 16 bytes in the final frame, so this message ends with an empty final frame instead.
        body  = IOStreams::Encrypted::Body.new(frame_key_of(full), EncryptedMessages.header(full).message_id, 16)
        empty = full.byteslice(0, header_length) + body.seal(plaintext.byteslice(0, 16)) +
                body.seal(plaintext.byteslice(16, 16)) + body.seal_final("")

        assert_equal [plaintext.byteslice(20, 12), ["0...4096", frames_range(2, 3)]], recorded(empty, 20..)
        assert_equal [plaintext.byteslice(0, 32), ["0...4096", frames_range(1, 2)]], recorded(empty, 0...32)
        assert_equal ["".b, ["0...4096", frames_range(3, 3)]], recorded(empty, 32..)
      end

      it "reads more of a header that is longer than 4 KiB" do
        long    = EncryptedMessages.build(plaintext, context: {"note" => "x" * 5000})
        length  = EncryptedMessages.header_length(long)
        data, asked = recorded(long, 0..3)

        assert_equal plaintext.byteslice(0..3), data
        assert_equal ["0...4096", "4096...8192", "#{length}...#{length + 56}"], asked
      end

      it "reads a range of the plaintext of a frame length that the writer chose, such as the default of 64 KiB" do
        data    = Random.new(7).bytes(200_000)
        path    = IOStreams.path(Dir.mktmpdir("iostreams_range"), "data.bin.encrypted")
        path.write(data)

        assert_equal data.byteslice(65_000, 70_000), path.read(range: 65_000...135_000)
        assert_equal data.byteslice(196_000..), path.read(range: 196_000..)
      ensure
        FileUtils.rm_rf(File.dirname(path.to_s)) if path
      end
    end

    describe "a changed message" do
      it "raises Corrupt for a changed byte in a frame that the range reads, and not in one that it does not" do
        changed = EncryptedMessages.flip(encrypted, EncryptedMessages.frame_offset(encrypted, 2, 16) + 20)

        assert_equal plaintext.byteslice(0..15), read_range(changed, 0..15)
        assert_equal plaintext.byteslice(32..), read_range(changed, 32..)
        assert_corrupt(changed, 20..21, "The encrypted data was changed or damaged: its authentication tag does not verify")
        assert_corrupt(changed, 10..40, "The encrypted data was changed or damaged: its authentication tag does not verify")
      end

      it "raises Corrupt for a changed byte in the tag of the final frame that the range reads" do
        changed = EncryptedMessages.flip(encrypted, encrypted.bytesize - 1)

        assert_equal plaintext.byteslice(0...48), read_range(changed, 0...48)
        assert_corrupt(changed, 48.., /authentication tag does not verify/)
      end

      it "raises Corrupt for a frame moved from elsewhere, by its sequence number" do
        first   = EncryptedMessages.frame_offset(encrypted, 1, 16)
        second  = EncryptedMessages.frame_offset(encrypted, 2, 16)
        swapped = encrypted.byteslice(0, first) + encrypted.byteslice(second, 48) + encrypted.byteslice(first, 48) +
                  encrypted.byteslice((second + 48)..)

        assert_corrupt(swapped, 0..3, "The encrypted data holds a frame numbered 2 where frame 1 belongs: its frames " \
                                      "were moved, removed or changed")
        assert_corrupt(swapped, 20..21, /holds a frame numbered 1 where frame 2 belongs/)
        assert_equal plaintext.byteslice(32..), read_range(swapped, 32..)
      end

      it "raises Corrupt for a changed byte in the header, for any range" do
        changed = EncryptedMessages.flip(encrypted, header_length - 1)

        assert_corrupt(changed, 0..3, /changed or damaged/)
        assert_corrupt(changed, 50.., /changed or damaged/)
      end

      it "raises Corrupt for a message whose frame is not where its size ends it, once the range reads that frame" do
        cut = encrypted.byteslice(0, EncryptedMessages.frame_offset(encrypted, 3, 16))

        assert_equal plaintext.byteslice(0..15), read_range(cut, 0..15)
        assert_corrupt(cut, 0.., "Frame 2 of the encrypted data is not its final frame, though its size ends with it: " \
                                 "it was cut short")
      end

      it "raises Corrupt for a size that does not end with a final frame, once the range needs the size" do
        cut = encrypted.byteslice(0, EncryptedMessages.frame_offset(encrypted, 3, 16) + 10)

        assert_equal plaintext.byteslice(0..15), read_range(cut, 0..15)
        assert_corrupt(cut, 0.., "The encrypted data is #{cut.bytesize} bytes, which does not end with a final frame, " \
                                 "after its header of #{header_length} bytes and frames of 16 bytes of plaintext: it " \
                                 "was cut short, or more data follows it")
      end

      it "raises Corrupt for data after the final frame, once the range reads the final frame" do
        ["\x00".b, "\x00".b * 31, "\x00".b * 48, encrypted].each do |more|
          longer = encrypted + more

          assert_equal plaintext.byteslice(0..15), read_range(longer, 0..15)
          assert_corrupt(longer, 40..49, "The encrypted data holds more data after its final frame")
          assert_corrupt(longer, 0.., /\AThe encrypted data (holds more data after its final frame|is \d+ bytes)|\AFrame 4 /)
        end
      end

      it "raises Corrupt for data after a final frame that holds the frame length, which the size cannot tell" do
        full = EncryptedMessages.build(plaintext.byteslice(0, 48))

        [1, 5, 31].each do |count|
          assert_corrupt(full + ("x" * count), 0...48, "The encrypted data holds more data after its final frame")
          assert_corrupt(full + ("x" * count), 40...48, "The encrypted data holds more data after its final frame")
        end
      end

      it "raises Corrupt for a message cut short to an empty final frame, for a range that runs to the end" do
        cut = encrypted.byteslice(0, EncryptedMessages.frame_offset(encrypted, 3, 16)) + ("\x00".b * 40)

        assert_equal plaintext.byteslice(0...32), read_range(cut, 0...32)
        assert_corrupt(cut, 0.., /holds a frame numbered 0 where frame 3 belongs/)
        assert_corrupt(cut, 10..200, /holds a frame numbered 0 where frame 3 belongs/)
        assert_corrupt(cut, 40.., /holds a frame numbered 0 where frame 3 belongs/)
      end

      it "raises Corrupt for data that is empty, or not an encrypted message" do
        assert_corrupt("", 0..3, "The encrypted data is empty")
        assert_corrupt("plain text", 0..3, /\AThe data is not encrypted data/)
      end
    end

    describe "keys and the encryption context" do
      let(:asked) { [] }
      let(:recording) do
        asked   = self.asked
        keyring = Object.new
        keyring.define_singleton_method(:wrap) { |data_key, context| TEST_KEYRING.wrap(data_key, context) }
        keyring.define_singleton_method(:unwrap) do |wrapped_keys, context|
          asked << context.to_h
          TEST_KEYRING.unwrap(wrapped_keys, context)
        end
        keyring
      end

      it "raises MissingKey when no keyring unwraps its data key" do
        other = IOStreams.keyring(:raw_aes, namespace: "acme", name: "other", key: IOStreams.generate_key)
        error = assert_raises(IOStreams::Errors::MissingKey) { read_range(encrypted, 0..3, keyring: other) }

        assert_match(/\ANo keyring unwraps a data key of the encrypted data/, error.message)
      end

      it "raises MissingKey for a changed byte in the wrapped data key of its keyring" do
        wrapped = EncryptedMessages.header(encrypted).wrapped_keys.first.serialize
        offset  = encrypted.b.index(wrapped.b) + wrapped.bytesize - 1

        assert_raises(IOStreams::Errors::MissingKey) { read_range(EncryptedMessages.flip(encrypted, offset), 0..3) }
      end

      it "reads with the keyrings that the keyring option names, and checks the pairs that the context option requires" do
        message = EncryptedMessages.build(plaintext, context: {"tenant" => "42"})

        assert_equal plaintext.byteslice(1..2), read_range(message, 1..2, keyring: recording, context: {"tenant" => "42"})
        assert_equal [{"tenant" => "42"}], asked
      end

      it "raises Corrupt for an encryption context that lacks a pair that it requires, before any keyring is asked" do
        message = EncryptedMessages.build(plaintext, context: {"tenant" => "42"})

        assert_corrupt(message, 0..3, /where reading requires "tenant" => "7"\z/, keyring: recording, context: {"tenant" => "7"})
        assert_empty asked
      end

      it "raises ArgumentError for an option that it does not take, and for a keyring that is not registered" do
        assert_raises(ArgumentError) { read_range(encrypted, 0..3, bogus: 1) }
        assert_raises(ArgumentError) { read_range(encrypted, 0..3, keyring: :missing) }
      end

      it "accepts the options of the writer, which it ignores" do
        assert_equal plaintext.byteslice(0..3), read_range(encrypted, 0..3, frame_length: 1024)
      end
    end

    describe "a signed message" do
      let(:signing_key) { EncryptedMessages.new_signing_key }
      let(:signed) { EncryptedMessages.signed(plaintext, signing_key: signing_key) }

      it "reads its ranges, each frame that it reads verified with the data key" do
        [0..3, 18..21, 10..40, 48..49, 45..100, 0.., 49.., 20..].each do |range|
          assert_equal plaintext.byteslice(range), read_range(signed, range), range.inspect
        end
        assert_equal "".b, read_range(signed, 50..)
        assert_equal "".b, read_range(signed, 60..70)
      end

      it "reads the same bytes as a whole read, for every range, with frames of any length" do
        [1, 7, 16].each do |frame_length|
          [0, frame_length, (3 * frame_length) + 5].uniq.each do |size|
            data    = Random.new(size).bytes(size)
            message = EncryptedMessages.signed(data, signing_key: signing_key, frame_length: frame_length)

            (0..(size + 2)).each do |first|
              assert_equal data.byteslice(first..).to_s.b, read_range(message, first..)
              (first..(size + 3)).each do |stop|
                assert_equal data.byteslice(first...stop).to_s.b, read_range(message, first...stop),
                             "Frames of #{frame_length} bytes, a plaintext of #{size}, the range #{first}...#{stop}"
              end
            end
          end
        end
      end

      it "does not verify its signature, which covers the whole message" do
        forged = EncryptedMessages.signed(plaintext, signing_key: signing_key, signature: "\x30\x00".b)

        assert_equal plaintext.byteslice(20..), read_range(forged, 20..)
        _, error = EncryptedMessages.read(forged)

        assert_kind_of IOStreams::Errors::Corrupt, error
      end

      it "reads the header, then the start of each frame that can be its final frame, for a range that may reach the end" do
        data, asked = recorded(signed, 45..)
        length      = EncryptedMessages.header_length(signed)

        assert_equal plaintext.byteslice(45..), data
        assert_equal "0...4096", asked.first
        assert_equal "#{length + 144}...#{length + 168}", asked[-2]
        assert_equal "#{length + 96}...#{length + 202}", asked.last
      end

      it "reads only the header and the frames of a range that ends within the plaintext that its size holds" do
        message = EncryptedMessages.signed(Random.new(3).bytes(1000), signing_key: signing_key)
        length  = EncryptedMessages.header_length(message)

        assert_equal ["0...4096", "#{length}...#{length + 58}"], recorded(message, 0..3).last
      end

      it "raises Corrupt for data after its footer, or a footer missing or cut short, once the range reads the final frame" do
        # A signature of a fixed length, since one that ECDSA makes is from 102 to 104 bytes, and a range does not verify it.
        fixed  = EncryptedMessages.signed(plaintext, signing_key: signing_key, signature: "s" * 103)
        footer = fixed.bytesize - EncryptedMessages.body_end(fixed)

        assert_corrupt("#{fixed}x", 40.., "The encrypted data holds more data after its footer")
        assert_corrupt("#{fixed}xy", 48..49, "The encrypted data holds more data after its footer")
        assert_corrupt(fixed.byteslice(0, fixed.bytesize - footer), 0..,
                       /\AThe encrypted data is \d+ bytes, which does not end with a final frame/)
        assert_corrupt(fixed.byteslice(0, fixed.bytesize - 1), 40..49, "The encrypted data ends within the signature in its footer")
        assert_equal plaintext.byteslice(0..15), read_range("#{fixed}x", 0..15)
      end

      it "reads a message whose signature is as long as one can be, and raises Corrupt once a byte follows its footer" do
        longest = EncryptedMessages.signed(plaintext, signing_key: signing_key, signature: "s" * 104)

        assert_equal plaintext.byteslice(20..), read_range(longest, 20..)
        assert_corrupt("#{longest}x", 40.., /\AThe encrypted data is \d+ bytes, which does not end with a final frame/)
      end

      it "raises Corrupt for a forged empty final frame after a message cut short, for a range that runs to the end" do
        cut    = signed.byteslice(0, EncryptedMessages.frame_offset(signed, 3, 16))
        head   = [0xFFFF_FFFF, 3, 0, 0, 3, 0].pack("NNNNNN")
        forged = cut + head + ("t" * 16) + EncryptedMessages.footer("s" * 103)

        assert_equal plaintext.byteslice(0...32), read_range(forged, 0...32)
        assert_corrupt(forged, 0.., "The encrypted data was changed or damaged: its authentication tag does not verify")
        assert_corrupt(forged, 10..200, "The encrypted data was changed or damaged: its authentication tag does not verify")
      end

      it "raises Corrupt for a size that does not end with its final frame and a footer" do
        longer = signed + ("\x00".b * 200)

        assert_equal plaintext.byteslice(0..3), read_range(longer, 0..3)
        assert_corrupt(longer, 0.., /, then a footer of up to 106 bytes: it was cut short, or more data follows it\z/)
      end

      it "raises Corrupt for an encryption context without a public key, before any keyring is asked" do
        asked   = []
        keyring = Object.new
        keyring.define_singleton_method(:unwrap) { |*| asked << :unwrap }
        keyring.define_singleton_method(:wrap) { |*| nil }

        assert_corrupt(EncryptedMessages.signed(plaintext, public_key: nil), 0..3, /lacks the public key/, keyring: keyring)
        assert_empty asked
      end
    end

    describe "a source that does not know its size" do
      # Returns [String] the plaintext of the range of the message, read from a pipe.
      def read_pipe(message, range)
        reader, writer = IO.pipe
        writer.binmode
        thread = Thread.new do
          writer.write(message)
        rescue Errno::EPIPE, IOError
          nil
        ensure
          writer.close
        end
        IOStreams.stream(reader).stream(:encrypted).read(range: range)
      ensure
        reader&.close
        thread&.join
      end

      it "reads its frames in turn from the first, as a whole read does, handing on those of the range" do
        assert_equal plaintext.byteslice(18..21), read_pipe(encrypted, 18..21)
        assert_equal plaintext.byteslice(45..), read_pipe(encrypted, 45..100)
        assert_equal plaintext.byteslice(20..), read_pipe(encrypted, 20..)
        assert_equal "".b, read_pipe(encrypted, 50..)
        assert_equal plaintext.byteslice(5..), read_pipe(EncryptedMessages.signed(plaintext), 5..)
      end

      it "reads a message larger than the first 4 KiB" do
        data = Random.new(9).bytes(20_000)

        assert_equal data.byteslice(10_000, 50), read_pipe(EncryptedMessages.build(data, frame_length: 1000), 10_000...10_050)
      end

      it "raises Corrupt for a changed frame that it reads before the range" do
        changed = EncryptedMessages.flip(encrypted, EncryptedMessages.frame_offset(encrypted, 1, 16) + 20)

        assert_raises(IOStreams::Errors::Corrupt) { read_pipe(changed, 20..21) }
      end

      it "raises Corrupt for data after the final frame, or after the footer of a signed message, once it reads the final frame" do
        signed = EncryptedMessages.signed(plaintext)
        error  = assert_raises(IOStreams::Errors::Corrupt) { read_pipe("#{encrypted}junk", 40..) }
        assert_equal "The encrypted data holds more data after its final frame", error.message

        error = assert_raises(IOStreams::Errors::Corrupt) { read_pipe("#{signed}x", 40..) }
        assert_equal "The encrypted data holds more data after its footer", error.message

        error = assert_raises(IOStreams::Errors::Corrupt) { read_pipe(signed.byteslice(0, EncryptedMessages.body_end(signed)), 40..) }
        assert_match(/\AThe encrypted data ends after its final frame, without the footer/, error.message)

        assert_equal plaintext.byteslice(0..3), read_pipe("#{encrypted}junk", 0..3)
      end
    end
  end

  describe IOStreams::Encrypted::Body do
    let(:body) { IOStreams::Encrypted::Body.new(Random.bytes(32), Random.bytes(32), 16) }

    it "knows where each frame starts, in the body and in its plaintext" do
      assert_equal([0, 48, 96], [1, 2, 3].map { |sequence| body.offset(sequence) })
      assert_equal([0, 16, 32], [1, 2, 3].map { |sequence| body.position(sequence) })
      assert_equal([1, 1, 2, 4], [0, 15, 16, 49].map { |position| body.sequence_at(position) })
    end

    it "knows the plaintext of a body of a size, and of the nearest sizes of a body when no body is of that size" do
      assert_equal([0, 0, 16, 16, 16, 32, 50], [0, 39, 56, 64, 88, 104, 186].map { |size| body.plaintext_size(size) })
    end

    it "knows the final frame of a body of a size, or that no body is of that size" do
      assert_equal [1, 0], body.final_frame(40)
      assert_equal [4, 2], body.final_frame(186)
      assert_equal [2, 16], body.final_frame(104)
      assert_nil body.final_frame(39)
      assert_nil body.final_frame(57)
    end

    it "knows the frames that can be the final frame of bodies of sizes" do
      assert_equal [4], body.final_frames(186, 186).to_a
      assert_equal [2, 3, 4], body.final_frames(100, 186).to_a
      assert_empty body.final_frames(0, 39).to_a
    end

    it "opens the frame of a sequence number, checking the sequence number of each frame that it opens" do
      key     = Random.bytes(32)
      id      = Random.bytes(32)
      writer  = IOStreams::Encrypted::Body.new(key, id, 4)
      frames  = writer.seal("abcd") + writer.seal("efgh") + writer.seal_final("ij")
      second  = StringIO.new(frames.byteslice(36..))
      reader  = IOStreams::Encrypted::Body.new(key, id, 4).at(2)

      assert_equal ["efgh", false], reader.open(second)
      assert_equal ["ij", true], reader.open(second)
      error = assert_raises(IOStreams::Errors::Corrupt) { IOStreams::Encrypted::Body.new(key, id, 4).at(3).open(StringIO.new(frames.byteslice(36..))) }
      assert_includes error.message, "holds a frame numbered 2 where frame 3 belongs"
      assert_raises(ArgumentError) { body.at(0) }
    end

    it "knows the length that the start of the final frame records" do
      key   = Random.bytes(32)
      id    = Random.bytes(32)
      frame = IOStreams::Encrypted::Body.new(key, id, 16, sequence: 3).seal_final("abc")

      assert_equal 3, body.final_frame_length(frame, 3)
      assert_nil body.final_frame_length(frame, 4)
      assert_nil body.final_frame_length(frame.byteslice(0, 23), 3)
      assert_nil body.final_frame_length(IOStreams::Encrypted::Body.new(key, id, 16, sequence: 3).seal("a" * 16), 3)
    end
  end
end
