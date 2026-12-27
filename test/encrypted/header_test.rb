# frozen_string_literal: true

require_relative "../test_helper"
require_relative "aws_vector"

class EncryptedHeaderTest < Minitest::Test
  # An IO that records the length of each read.
  class RecordingIO < StringIO
    attr_reader :lengths

    def read(length = nil, *)
      (@lengths ||= []) << length
      super
    end
  end

  describe IOStreams::Encrypted::Header do
    let(:suite) { IOStreams::Encrypted::Suite::COMMIT_KEY }
    let(:data_key) { Random.bytes(32) }
    let(:message_id) { Random.bytes(32) }
    let(:keys) { suite.derive(data_key, message_id) }
    let(:context) { IOStreams::Encrypted::Context.new("tenant" => "42", "purpose" => "export") }
    let(:wrapped_keys) do
      [
        IOStreams::Encrypted::WrappedKey.new(provider_id: "acme", provider_info: "files-2026\x00\x01".b, ciphertext: Random.bytes(48)),
        IOStreams::Encrypted::WrappedKey.new(provider_id: "fournisseur-é", provider_info: "", ciphertext: Random.bytes(10))
      ]
    end
    let(:header) do
      IOStreams::Encrypted::Header.new(
        suite: suite, message_id: message_id, context: context, wrapped_keys: wrapped_keys, frame_length: 65_536,
        commitment: keys.commitment
      )
    end
    let(:sealed) { header.seal(keys.frame_key) }

    def read(bytes, **)
      IOStreams::Encrypted::Header.read(StringIO.new(bytes), **)
    end

    def assert_corrupt(message, &)
      error = assert_raises(IOStreams::Errors::Corrupt, &)

      assert_instance_of IOStreams::Errors::StreamFailure, error
      assert_equal message, error.message
    end

    # Returns [String] the sealed header with the supplied bytes in place of those at the offset.
    def replace(offset, bytes)
      sealed.dup.tap { |data| data[offset, bytes.bytesize] = bytes.b }
    end

    # Returns [Integer] the offset of the field that follows the wrapped data keys: the content type.
    def content_type_offset
      header.body.bytesize - 37
    end

    describe "#seal" do
      it "writes the body followed by its tag" do
        assert_equal header.body + header.seal(keys.frame_key).byteslice(-16, 16), sealed
        assert_equal header.body.bytesize + 16, sealed.bytesize
      end

      it "writes each field of the body in turn" do
        body = header.body

        assert_equal [2, 0x0478], body.unpack("Cn")
        assert_equal message_id, body.byteslice(3, 32)
        assert_equal [context.serialize.bytesize].pack("n") + context.serialize, body.byteslice(35, 2 + context.serialize.bytesize)
        assert_equal [2, 65_536].pack("CN") + keys.commitment, body.byteslice(-37, 37)
      end
    end

    describe ".read" do
      it "reads every field of a header that was written" do
        read = read(sealed)

        assert_equal suite, read.suite
        assert_equal message_id, read.message_id
        assert_equal context, read.context
        assert_equal wrapped_keys, read.wrapped_keys
        assert_equal "fournisseur-é", read.wrapped_keys.last.provider_id
        assert_equal Encoding::UTF_8, read.wrapped_keys.last.provider_id.encoding
        assert_equal 65_536, read.frame_length
        assert_equal keys.commitment, read.commitment
        assert_equal sealed.byteslice(-16, 16), read.tag
        assert_equal header.body, read.body
      end

      it "reads a header of AWS's test vectors, which it writes back byte for byte" do
        read = read(AwsVector::HEADER)

        assert_equal suite, read.suite
        assert_equal AwsVector::MESSAGE_ID, read.message_id
        assert_equal AwsVector::CONTEXT, read.context.to_h
        assert_equal 512, read.frame_length
        assert_equal ["aws-raw-vectors-persistant"], read.wrapped_keys.map(&:provider_id)
        assert_equal AwsVector::COMMITMENT, read.commitment
        assert_equal AwsVector::HEADER.unpack1("H*"), (read.body + read.tag).unpack1("H*")
      end

      it "reads nothing after the tag" do
        input = StringIO.new("#{sealed}the first frame")
        IOStreams::Encrypted::Header.read(input)

        assert_equal "the first frame", input.read
      end

      it "knows its length in a message, the bytes that it was read from, after which the frames start" do
        input = StringIO.new("#{sealed}the first frame")

        assert_equal sealed.bytesize, IOStreams::Encrypted::Header.read(input).length
        assert_equal sealed.bytesize, input.pos
        assert_equal sealed.bytesize, header.length
      end

      it "reads a header of the signed suite, which a reader refuses for itself" do
        signed = IOStreams::Encrypted::Suite::COMMIT_KEY_ECDSA_P384

        assert_equal signed, read(replace(1, [0x0578].pack("n"))).suite
      end

      it "reads a header of an encryption context whose pairs are not in the order of their keys, and writes it back" do
        unsorted = ([2].pack("n") + %w[tenant 42 Purpose export].map { |text| [text.bytesize].pack("n") + text }.join).b
        body     = header.body.byteslice(0, 35) + [unsorted.bytesize].pack("n") + unsorted +
                   header.body.byteslice((37 + context.serialize.bytesize)..)
        read     = read("#{body}#{'t' * 16}")

        assert_equal %w[tenant Purpose], read.context.to_h.keys
        assert_equal body, read.body
      end

      it "raises Corrupt for no data" do
        assert_corrupt("The encrypted data is empty") { read("") }
      end

      it "raises Corrupt for data that ends within any field" do
        (1...sealed.bytesize).each do |length|
          error = assert_raises(IOStreams::Errors::Corrupt) { read(sealed.byteslice(0, length)) }

          assert_match(/\AThe encrypted data ends within the /, error.message)
        end
      end

      it "names the field that the data ends within" do
        assert_corrupt("The encrypted data ends within the message ID of its header") { read(sealed.byteslice(0, 10)) }
        assert_corrupt("The encrypted data ends within the authentication tag of its header") { read(sealed.byteslice(0, sealed.bytesize - 1)) }
        assert_corrupt("The encrypted data ends within the length of the provider information of wrapped data key 2 in its header") do
          read(header.body.byteslice(0, header.body.index("fournisseur-é".b) + "fournisseur-é".bytesize + 1))
        end
      end

      it "raises Corrupt for version 1 of the message format" do
        assert_corrupt("The encrypted data is in version 1 of the message format, which IOStreams does not read") do
          read(replace(0, "\x01\x80"))
        end
      end

      it "raises Corrupt for data that does not start with a version" do
        assert_corrupt("The data is not encrypted data: its first byte, 0x69, is not a version") { read("id,name\n1,Jack\n") }
      end

      it "raises Corrupt for an algorithm suite of another version, or that is unknown" do
        assert_corrupt("The algorithm suite 0x0178 in the header of the encrypted data is not one of version 2 of the message format") do
          read(replace(1, [0x0178].pack("n")))
        end
        assert_corrupt("The algorithm suite 0x0479 in the header of the encrypted data is not one of version 2 of the message format") do
          read(replace(1, [0x0479].pack("n")))
        end
      end

      it "raises Corrupt for content that is not framed" do
        assert_corrupt("The encrypted data is not framed, content type 1, which IOStreams does not read") do
          read(replace(content_type_offset, [1, 0].pack("CN")))
        end
      end

      it "raises Corrupt for an unknown content type" do
        assert_corrupt("The content type 3 in the header of the encrypted data is not one of the message format") do
          read(replace(content_type_offset, "\x03"))
        end
      end

      it "raises Corrupt for a frame length of 0" do
        assert_corrupt("The frame length in the header of the encrypted data is 0") do
          read(replace(content_type_offset + 1, "\x00\x00\x00\x00"))
        end
      end

      it "raises Corrupt for a header without wrapped data keys" do
        offset = 37 + context.serialize.bytesize

        assert_corrupt("The header of the encrypted data holds no wrapped data keys") { read(replace(offset, "\x00\x00")) }
      end

      it "raises Corrupt for more wrapped data keys than are read, before it reads any of them" do
        offset = 37 + context.serialize.bytesize
        input  = RecordingIO.new(replace(offset, "\xFF\xFF".b))

        assert_corrupt("The header of the encrypted data holds 65535 wrapped data keys, more than the 16 that are read") do
          IOStreams::Encrypted::Header.read(input, max_wrapped_keys: 16)
        end
        assert_equal offset + 2, input.pos
        assert_corrupt("The header of the encrypted data holds 2 wrapped data keys, more than the 1 that are read") do
          read(sealed, max_wrapped_keys: 1)
        end
        assert_equal 2, read(sealed, max_wrapped_keys: 2).wrapped_keys.size
      end

      it "asks for no more than one field at a time" do
        input = RecordingIO.new(sealed)
        IOStreams::Encrypted::Header.read(input)

        assert_equal [1, 2, 32, 2, context.serialize.bytesize, 2, 2, 4, 2, 12, 2, 48, 2, 14, 2, 2, 10, 1, 4, 32, 16], input.lengths
      end

      it "raises Corrupt for a provider ID that is not UTF-8 text" do
        offset = 37 + context.serialize.bytesize + 4

        assert_corrupt("The provider ID of wrapped data key 1 in the header of the encrypted data is not valid UTF-8") do
          read(replace(offset, "\xFF"))
        end
      end

      it "raises Corrupt for an encryption context that is not valid" do
        assert_corrupt("The encryption context in the header holds no pairs, but is not empty") do
          read("#{header.body.byteslice(0, 35)}\x00\x02\x00\x00")
        end
      end

      it "raises ArgumentError for a limit on the wrapped data keys that is not from 1 to 65,535" do
        [0, 65_536, "16", nil].each do |max|
          error = assert_raises(ArgumentError) { read(sealed, max_wrapped_keys: max) }

          assert_equal "max_wrapped_keys must be an Integer from 1 to 65535: #{max.inspect}", error.message
        end
      end
    end

    describe "#frame_key" do
      it "returns the key of the frames, once the commitment and the tag verify with the data key" do
        assert_equal keys.frame_key, read(sealed).frame_key(data_key)
      end

      it "returns the key of the frames of a header of AWS's test vectors" do
        assert_equal AwsVector::FRAME_KEY.unpack1("H*"), read(AwsVector::HEADER).frame_key(AwsVector::DATA_KEY).unpack1("H*")
      end

      it "raises Corrupt for another data key, whose commitment is another" do
        assert_corrupt("The encrypted data was changed: the key commitment in its header is not the one to its data key") do
          read(sealed).frame_key(Random.bytes(32))
        end
      end

      it "raises Corrupt for a changed commitment" do
        offset = header.body.bytesize - 1

        assert_corrupt("The encrypted data was changed: the key commitment in its header is not the one to its data key") do
          read(replace(offset, (sealed.getbyte(offset) ^ 1).chr)).frame_key(data_key)
        end
      end

      it "raises Corrupt for a changed field that the commitment does not cover, or a changed tag" do
        [content_type_offset + 4, content_type_offset - 1, sealed.bytesize - 1].each do |offset|
          error = assert_raises(IOStreams::Errors::Corrupt) do
            read(replace(offset, (sealed.getbyte(offset) ^ 1).chr)).frame_key(data_key)
          end

          assert_equal "The encrypted data was changed or damaged: its authentication tag does not verify", error.message
        end
      end

      it "raises Corrupt for a changed message ID, from which another commitment is derived" do
        assert_raises(IOStreams::Errors::Corrupt) { read(replace(3, (sealed.getbyte(3) ^ 1).chr)).frame_key(data_key) }
      end

      it "raises Corrupt for a data key of another length, which a keyring unwrapped from the message" do
        [16, 31, 33, 48].each do |length|
          assert_corrupt("The data key of the encrypted data is #{length} bytes, not the 32 of its algorithm suite") do
            read(sealed).frame_key(data_key.byteslice(0, length).ljust(length, "\x01".b))
          end
        end
      end

      it "raises ArgumentError for a header that was not read" do
        error = assert_raises(ArgumentError) { header.frame_key(data_key) }

        assert_equal "A header that was not read has no tag to verify", error.message
      end

      it "raises ArgumentError for a data key that is not a String" do
        error = assert_raises(ArgumentError) { read(sealed).frame_key(nil) }

        assert_equal "A data key must be a String, not a NilClass", error.message
      end
    end

    describe ".new" do
      def build(**fields)
        IOStreams::Encrypted::Header.new(
          suite: suite, message_id: message_id, context: context, wrapped_keys: wrapped_keys, frame_length: 4096,
          commitment: keys.commitment, **fields
        )
      end

      it "holds frozen values" do
        assert_predicate header, :frozen?
        assert_predicate header.body, :frozen?
        assert_predicate header.wrapped_keys, :frozen?
        assert_predicate header.message_id, :frozen?
        refute_predicate wrapped_keys, :frozen?
      end

      it "takes frame lengths from 1 to 4 GiB less 1 byte" do
        assert_equal 1, read(build(frame_length: 1).seal(keys.frame_key)).frame_length
        assert_equal 0xFFFF_FFFF, read(build(frame_length: 0xFFFF_FFFF).seal(keys.frame_key)).frame_length
      end

      it "raises ArgumentError for a value that is not valid, or does not fit its field" do
        {
          suite:        [0x0478, nil],
          message_id:   [Random.bytes(31), nil],
          context:      [{"tenant" => "42"}],
          wrapped_keys: [[], wrapped_keys.first, [wrapped_keys.first.to_h], Array.new(65_536, wrapped_keys.first)],
          frame_length: [0, 0x1_0000_0000, 4096.0, "4096"],
          commitment:   [Random.bytes(33)],
          tag:          [Random.bytes(15)]
        }.each do |name, values|
          values.each do |value|
            error = assert_raises(ArgumentError) { build(name => value) }

            assert_match(/\AThe #{name} of a header must be /, error.message)
          end
        end
      end
    end
  end

  describe IOStreams::Encrypted::WrappedKey do
    it "holds the provider ID as UTF-8 text, and the provider information and ciphertext as binary, frozen" do
      wrapped_key = IOStreams::Encrypted::WrappedKey.new(
        provider_id: "café".encode("ISO-8859-1"), provider_info: +"files", ciphertext: "\xFF\x00".b
      )

      assert_equal "café", wrapped_key.provider_id
      assert_equal Encoding::UTF_8, wrapped_key.provider_id.encoding
      assert_equal Encoding::BINARY, wrapped_key.provider_info.encoding
      assert_equal "\xFF\x00".b, wrapped_key.ciphertext
      assert_predicate wrapped_key, :frozen?
      assert(wrapped_key.to_h.values.all?(&:frozen?))
    end

    it "reads a binary provider ID as the bytes of UTF-8 text" do
      wrapped_key = IOStreams::Encrypted::WrappedKey.new(provider_id: "café".b, provider_info: "b", ciphertext: "c")

      assert_equal "café", wrapped_key.provider_id
      assert_equal Encoding::UTF_8, wrapped_key.provider_id.encoding
    end

    it "compares its values" do
      first = IOStreams::Encrypted::WrappedKey.new(provider_id: "a", provider_info: "b", ciphertext: "c")

      assert_equal first, IOStreams::Encrypted::WrappedKey.new(provider_id: "a", provider_info: "b", ciphertext: "c")
      refute_equal first, IOStreams::Encrypted::WrappedKey.new(provider_id: "a", provider_info: "b", ciphertext: "d")
    end

    it "raises ArgumentError for a value that is not a String" do
      error = assert_raises(ArgumentError) do
        IOStreams::Encrypted::WrappedKey.new(provider_id: :acme, provider_info: "b", ciphertext: "c")
      end

      assert_equal "The provider_id of a wrapped key must be a String, not a Symbol", error.message
      assert_raises(ArgumentError) { IOStreams::Encrypted::WrappedKey.new(provider_id: "a", provider_info: nil, ciphertext: "c") }
      assert_raises(ArgumentError) { IOStreams::Encrypted::WrappedKey.new(provider_id: "a", provider_info: "b", ciphertext: 1) }
    end

    it "serializes each value preceded by its length in 2 bytes, which it reads back" do
      wrapped_key = IOStreams::Encrypted::WrappedKey.new(provider_id: "fournisseur-é", provider_info: "", ciphertext: "\xFF\x00".b)
      serialized  = "\x00\x0Efournisseur-\xC3\xA9\x00\x00\x00\x02\xFF\x00".b

      assert_equal serialized, wrapped_key.serialize
      assert_equal Encoding::BINARY, wrapped_key.serialize.encoding
      fields = IOStreams::Encrypted::FieldReader.new(StringIO.new(serialized), "The encrypted data")

      assert_equal wrapped_key, IOStreams::Encrypted::WrappedKey.read(fields, 1)
      assert_predicate fields, :eof?
    end

    it "raises Corrupt when it reads a provider ID that is not UTF-8 text, or data that ends within it" do
      fields = IOStreams::Encrypted::FieldReader.new(StringIO.new("\x00\x01\xFF\x00\x00\x00\x00".b), "The encrypted data")
      error  = assert_raises(IOStreams::Errors::Corrupt) { IOStreams::Encrypted::WrappedKey.read(fields, 3) }

      assert_equal "The provider ID of wrapped data key 3 in the header of the encrypted data is not valid UTF-8", error.message
      fields = IOStreams::Encrypted::FieldReader.new(StringIO.new("\x00\x01a\x00\x00\x00\x05abc".b), "The encrypted data")
      error  = assert_raises(IOStreams::Errors::Corrupt) { IOStreams::Encrypted::WrappedKey.read(fields, 2) }

      assert_equal "The encrypted data ends within the ciphertext of wrapped data key 2 in its header", error.message
    end

    it "raises ArgumentError for a provider ID that is not UTF-8 text" do
      assert_raises(ArgumentError) { IOStreams::Encrypted::WrappedKey.new(provider_id: "\xFF", provider_info: "b", ciphertext: "c") }
      assert_raises(ArgumentError) { IOStreams::Encrypted::WrappedKey.new(provider_id: "\xFF".b, provider_info: "b", ciphertext: "c") }
    end

    it "raises ArgumentError for a value longer than 65,535 bytes" do
      assert_raises(ArgumentError) do
        IOStreams::Encrypted::WrappedKey.new(provider_id: "a", provider_info: "b", ciphertext: "c" * 65_536)
      end
      assert_raises(ArgumentError) do
        IOStreams::Encrypted::WrappedKey.new(provider_id: "é" * 32_768, provider_info: "b", ciphertext: "c")
      end
    end

    it "raises ArgumentError for a missing or unknown value" do
      assert_raises(ArgumentError) { IOStreams::Encrypted::WrappedKey.new(provider_id: "a", provider_info: "b") }
      assert_raises(ArgumentError) do
        IOStreams::Encrypted::WrappedKey.new(provider_id: "a", provider_info: "b", ciphertext: "c", key: "d")
      end
    end
  end
end
