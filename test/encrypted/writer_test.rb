# frozen_string_literal: true

require_relative "../test_helper"
require_relative "messages"

class EncryptedWriterTest < Minitest::Test
  describe IOStreams::Encrypted::Writer do
    let(:plaintext) { Random.bytes(50) }
    let(:dir) { Dir.mktmpdir("iostreams") }

    after do
      FileUtils.rm_rf(dir)
    end

    # Returns [String] the message that the writer writes of the plaintext, with the supplied options, in writes of
    # the supplied number of bytes.
    def write(data, part: 7, **options)
      output = StringIO.new(+"".b)
      IOStreams.stream(output).stream(:encrypted, **options).writer do |io|
        data.bytes.each_slice(part) { |bytes| io.write(bytes.pack("C*")) }
      end
      output.string
    end

    def read(message, **)
      IOStreams.stream(StringIO.new(message)).stream(:encrypted, **).read.b
    end

    describe "the message" do
      it "has a header of suite 0x0478, framed, of the frame length, with the data key wrapped by the keyring" do
        message = write(plaintext, frame_length: 16, context: {"tenant" => "42"})
        header  = EncryptedMessages.header(message)

        assert_equal IOStreams::Encrypted::Suite::COMMIT_KEY, header.suite
        assert_equal 16, header.frame_length
        assert_equal({"tenant" => "42"}, header.context.to_h)
        assert_equal 1, header.wrapped_keys.size
        assert_equal "iostreams-test", header.wrapped_keys.first.provider_id
        assert_equal 32, header.frame_key(TEST_KEYRING.unwrap(header.wrapped_keys, header.context)).bytesize
      end

      it "seals each frame length of plaintext in a frame, and the rest in the final frame" do
        message = write(plaintext, frame_length: 16)
        length  = EncryptedMessages.header_length(message)

        # 3 frames of 16 bytes, and the final frame of 2.
        assert_equal length + (3 * (EncryptedMessages::FRAME_OVERHEAD + 16)) + EncryptedMessages::FINAL_FRAME_OVERHEAD + 2,
                     message.bytesize
        final = message.byteslice(EncryptedMessages.frame_offset(message, 4, 16), 8)

        assert_equal [0xFFFF_FFFF, 4], final.unpack("NN")
        assert_equal plaintext, read(message)
      end

      it "seals the last frame length of plaintext in the final frame, which is empty only without any plaintext" do
        message = write(plaintext.byteslice(0, 32), frame_length: 16)

        assert_equal [0xFFFF_FFFF, 2], message.byteslice(EncryptedMessages.frame_offset(message, 2, 16), 8).unpack("NN")
        assert_equal plaintext.byteslice(0, 32), read(message)

        empty = write("", frame_length: 16)

        assert_equal EncryptedMessages.header_length(empty) + EncryptedMessages::FINAL_FRAME_OVERHEAD, empty.bytesize
        assert_equal "", read(empty)
      end

      it "seals the same frames whatever the size of each write" do
        [plaintext, plaintext.byteslice(0, 32)].each do |data|
          sizes = [1, 15, 16, 17, 33, data.bytesize].map do |part|
            message = write(data, part: part, frame_length: 16)

            assert_equal data, read(message)
            message.bytesize
          end

          assert_equal 1, sizes.uniq.size
        end
      end

      it "seals text in one write as its bytes, splitting a character between frames" do
        text    = "café, naïve, " * 10
        output  = StringIO.new(+"".b)
        IOStreams.stream(output).stream(:encrypted, frame_length: 16).writer do |io|
          io << "\xFF".b
          io << text
        end

        assert_equal "\xFF".b + text.b, read(output.string)
      end

      it "writes frames of 64 KiB by default" do
        data    = Random.bytes(150_000)
        message = write(data, part: 70_000)

        assert_equal 65_536, EncryptedMessages.header(message).frame_length
        assert_equal data, read(message)
      end

      it "writes text as its bytes, in whichever encoding it is, also after bytes that are not ASCII" do
        output = StringIO.new(+"".b)
        IOStreams.stream(output).stream(:encrypted, frame_length: 16).writer do |io|
          io << "\xFF".b
          "café, naïve\n".each_char { |char| io << char }
          io << "naïve".encode("ISO-8859-1")
        end

        assert_equal "\xFF".b + "café, naïve\n".b + "naïve".encode("ISO-8859-1").b, read(output.string)
      end

      it "uses a new data key and message ID for each message" do
        first  = EncryptedMessages.header(write(plaintext))
        second = EncryptedMessages.header(write(plaintext))

        refute_equal first.message_id, second.message_id
        refute_equal first.wrapped_keys.first.ciphertext, second.wrapped_keys.first.ciphertext
      end

      it "wraps the data key with each keyring of an Array of names, in their order" do
        archive = IOStreams.keyring(:raw_aes, namespace: "acme", name: "archive", key: IOStreams.generate_key)
        with_keyrings(default: TEST_KEYRING, archive: archive) do
          header = EncryptedMessages.header(write(plaintext, keyring: %i[default archive]))

          assert_equal %w[iostreams-test acme], header.wrapped_keys.map(&:provider_id)
        end
      end
    end

    describe "a write that does not finish" do
      it "leaves a message without its final frame when the block raises, which reads as Corrupt" do
        output = StringIO.new(+"".b)
        assert_raises(RuntimeError) do
          IOStreams.stream(output).stream(:encrypted, frame_length: 16).writer do |io|
            io.write(plaintext)
            raise("The source failed")
          end
        end

        handed_on, error = EncryptedMessages.read(output.string)

        assert_kind_of IOStreams::Errors::Corrupt, error
        assert_equal "The encrypted data ends after frames 1 to 3, without its final frame: it was cut short", error.message
        assert_equal plaintext.byteslice(0, 48), handed_on
      end

      it "discards the file of a path when the block raises" do
        path = IOStreams.path(dir, "people.csv.encrypted")
        assert_raises(RuntimeError) do
          path.writer do |io|
            io << "id,name\n"
            raise("The source failed")
          end
        end

        refute_predicate path, :exist?
      end

      it "keeps a whole message when the block leaves early with break" do
        path = IOStreams.path(dir, "people.csv.encrypted")
        path.writer do |io|
          io << "id,name\n"
          break
        end

        assert_equal "id,name\n", path.read
      end
    end

    describe "the stream" do
      let(:path) { IOStreams.path(dir, "people.csv.encrypted").option(:encrypted, frame_length: 16) }

      # Returns [Integer] the bytes of the file that hold its header and the supplied number of frames, not the final one.
      def frames_size(count)
        EncryptedMessages.header_length(File.binread(path.to_s)) + (count * (EncryptedMessages::FRAME_OVERHEAD + 16))
      end

      it "flushes the frames written so far to the file, but not the frame in progress, and returns itself" do
        path.writer do |io|
          io << ("a" * 20)

          assert_same io, io.flush
          assert_equal frames_size(1), File.size(path.to_s)

          # Its frame is full, but is written only once more plaintext follows it, which the final frame could hold.
          io << ("b" * 12)
          io.flush.flush

          assert_equal frames_size(1), File.size(path.to_s)
          io.flush.puts("c")

          assert_raises(ArgumentError) { io.flush(true) }
        end

        assert_equal "#{'a' * 20}#{'b' * 12}c\n", path.read
      end

      it "flushes within a zip file" do
        path = IOStreams.path(dir, "people.csv.encrypted.zip")
        path.writer do |io|
          io.puts("id,name")

          assert_same io, io.flush.flush
          io.flush.puts("1,Jack")
        end

        assert_equal "id,name\n1,Jack\n", path.read
      end

      # The final frame ends the message, so a final frame written within the block would leave what follows it outside
      # the message, unless the stream takes no more, as it does once closed, see below.
      it "has no #finish, since only the writer writes the final frame, once the block returns" do
        path.writer do |io|
          io << ("a" * 20)

          assert_raises(NoMethodError) { io.finish }
          io << ("b" * 20)
        end

        assert_equal "#{'a' * 20}#{'b' * 20}", path.read
      end

      # Asserts that every method of the stream that writes or flushes raises IOError with the supplied message, as
      # `IO#write` and `IO#flush` do once the IO is closed, and that none of them writes to the output.
      def assert_finished(stream, output, message = "The stream of the .encrypted writer is finished, since its block " \
                                                    "has ended: write to it only within the block")
        written = output.string.dup
        calls   = [
          -> { stream << ("a" * 40) }, -> { stream.write("") }, -> { stream.write }, -> { stream.print },
          -> { stream.puts }, -> { stream.printf("a") }, -> { stream.flush }
        ]
        calls.each do |call|
          error = assert_raises(IOError) { call.call }

          assert_equal message, error.message
        end
        assert_equal written, output.string
      end

      describe "#close" do
        # An output stream that records what was written when it was flushed.
        let :output do
          Class.new(StringIO) do
            attr_reader :flushed

            def flush
              @flushed = string.dup
              self
            end
          end.new(+"".b)
        end

        it "writes the final frame at once, and flushes it, leaving the output stream open" do
          stream = IOStreams.stream(output).stream(:encrypted, frame_length: 16).writer do |io|
            io << ("a" * 20)

            assert_nil io.close
            assert_predicate io, :closed?
            assert_equal output.string, output.flushed
            assert_equal "a" * 20, read(output.string)
            assert_nil io.close
            assert_finished(io, output, "closed stream")
            io
          end

          refute_predicate output, :closed?
          assert_equal "a" * 20, read(output.string)
          # Nothing more is written once the block returns, nor can be.
          assert_finished(stream, output, "closed stream")
        end

        it "writes the final frame of no plaintext before anything is written" do
          IOStreams.stream(output).stream(:encrypted).writer(&:close)

          assert_equal "", read(output.string)
        end

        it "keeps the message complete when the block then raises" do
          assert_raises(ArgumentError) do
            IOStreams.stream(output).stream(:encrypted, frame_length: 16).writer do |io|
              io << ("a" * 40)
              io.close
              raise(ArgumentError, "The source failed")
            end
          end

          assert_equal "a" * 40, read(output.string)
        end
      end

      it "raises once the block returns, rather than losing what is written, or writing it after the final frame" do
        output = StringIO.new(+"".b)
        stream = IOStreams.stream(output).stream(:encrypted, frame_length: 16).writer do |io|
          io << "id,name\n"
          io
        end

        assert_finished(stream, output)
        assert_equal "id,name\n", read(output.string)
      end

      it "raises once the block raises, rather than writing frames to an output that is not complete" do
        output = StringIO.new(+"".b)
        stream = nil
        assert_raises(RuntimeError) do
          IOStreams.stream(output).stream(:encrypted, frame_length: 16).writer do |io|
            stream = io
            io << "id,name\n"
            raise("The source failed")
          end
        end

        assert_finished(stream, output)
        assert_kind_of IOStreams::Errors::Corrupt, EncryptedMessages.read(output.string).last
      end
    end

    describe ".check" do
      let(:path) { IOStreams.path(dir, "people.csv.encrypted") }

      before do
        path.write("id,name\n1,Jack\n")
      end

      # Raises the ArgumentError of the write with the supplied options, which must keep the existing file.
      def refused(**options)
        error = assert_raises(ArgumentError) do
          IOStreams.path(dir, "people.csv.encrypted").option(:encrypted, **options).writer(:hash) { |io| io << {"id" => 2} }
        end
        assert_equal "id,name\n1,Jack\n", path.read
        error
      end

      it "raises before the output opens without a :default keyring" do
        with_keyrings(archive: TEST_KEYRING) do
          error = assert_raises(ArgumentError) { path.writer(:hash) { |io| io << {"id" => 2} } }

          assert_equal "No keyring is registered as :default: register one with IOStreams.register_keyring(:default, " \
                       "keyring). Registered: :archive.", error.message
          assert_equal "id,name\n1,Jack\n", IOStreams.path(path).option(:encrypted, keyring: :archive).read
        end
      end

      it "raises before the output opens for a keyring that is not registered" do
        assert_includes refused(keyring: :audit).message, "No keyring is registered as :audit"
        assert_includes refused(keyring: [:default, "audit"]).message, "No keyring is registered as :audit"
        assert_includes refused(keyring: "secret-key-text").message, "No keyring is registered as :\"secret-key-text\""
      end

      it "raises before the output opens for more keyrings than a reader reads" do
        keyrings = Array.new(17) { |i| IOStreams.keyring(:raw_aes, namespace: "acme", name: "k#{i}", key: IOStreams.generate_key) }
        with_keyrings(keyrings.each_with_index.to_h { |keyring, i| [:"k#{i}", keyring] }.merge(default: TEST_KEYRING)) do
          error = refused(keyring: Array.new(17) { |i| :"k#{i}" })

          assert_equal "The keyring option names 17 keyrings, more than the 16 whose wrapped data keys a reader reads",
                       error.message
        end
      end

      it "raises before the output opens for a key of the context that the format reserves" do
        error = refused(context: {"aws-crypto-public-key" => "AAAA"})

        assert_equal "The encryption context cannot hold the key \"aws-crypto-public-key\", since keys that start with " \
                     "\"aws-crypto-\" are reserved for the AWS Encryption SDK", error.message
      end

      it "raises before the output opens for a context that is not a Hash of Strings" do
        assert_includes refused(context: {"tenant" => 42}).message, "must be a String, not a Integer"
        assert_includes refused(context: {tenant: "42"}).message, "must be a String, not a Symbol"
        assert_includes refused(context: [%w[tenant 42]]).message, "must be a Hash of Strings, not a Array"
      end

      it "raises before the output opens for a frame length out of range" do
        [0, -1, (16 * 1024 * 1024) + 1, "65536", 1.5].each do |frame_length|
          assert_equal "Invalid frame_length #{frame_length.inspect}: supply an Integer from 1 to 16777216, 16 MiB, the " \
                       "bytes of plaintext in each frame", refused(frame_length: frame_length).message
        end
      end

      it "raises before the output opens for a keyring option that is not a name, an Array or a keyring" do
        assert_includes refused(keyring: 42).message, "not a Integer"
      end

      it "takes the largest frame length that a reader reads" do
        assert_nil IOStreams::Encrypted::Writer.check(frame_length: 16 * 1024 * 1024)
        assert_nil IOStreams::Encrypted::Writer.check(frame_length: 1)
      end
    end

    describe "a keyring" do
      it "raises when its #wrap does not return a wrapped data key" do
        keyring = Object.new
        def keyring.wrap(data_key, _context) = data_key
        def keyring.unwrap(_wrapped_keys, _context) = nil

        error = assert_raises(ArgumentError) { write(plaintext, keyring: keyring) }

        assert_equal "The keyring Object returned a String from #wrap, rather than an IOStreams::Encrypted::WrappedKey",
                     error.message
      end

      it "receives the data key and the encryption context" do
        received = []
        keyring  = Object.new
        keyring.define_singleton_method(:wrap) do |data_key, context|
          received << data_key << context
          TEST_KEYRING.wrap(data_key, context)
        end
        keyring.define_singleton_method(:unwrap) { |wrapped_keys, context| TEST_KEYRING.unwrap(wrapped_keys, context) }

        message = write(plaintext, keyring: keyring, context: {"tenant" => "42"})

        assert_equal 32, received.first.bytesize
        assert_predicate received.first, :frozen?
        assert_equal({"tenant" => "42"}, received.last.to_h)
        assert_equal plaintext, read(message, keyring: keyring)
      end
    end

    describe IOStreams::Encrypted::Body do
      let(:body) { IOStreams::Encrypted::Body.new(Random.bytes(32), Random.bytes(32), 4) }

      it "raises once a message holds as many frames as the format numbers, so that only the final frame can follow" do
        body.instance_variable_set(:@sequence, 0xFFFF_FFFE)
        body.seal("abcd")

        error = assert_raises(RangeError) { body.seal("abcd") }

        assert_equal "The data is longer than an encrypted file holds in frames of 4 bytes: write it with a larger " \
                     "frame_length", error.message
        assert_equal [0xFFFF_FFFF, 0xFFFF_FFFF], body.seal_final("ab").unpack("NN")
      end

      it "raises for a frame of another length" do
        assert_raises(ArgumentError) { body.seal("abc") }
        assert_raises(ArgumentError) { body.seal_final("abcde") }
      end
    end
  end
end
