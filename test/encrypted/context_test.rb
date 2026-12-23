# frozen_string_literal: true

require_relative "../test_helper"
require_relative "aws_vector"

class EncryptedContextTest < Minitest::Test
  describe IOStreams::Encrypted::Context do
    # Returns [String] the serialization of the pairs, in the order supplied.
    def serialized(*pairs)
      fields = pairs.flatten.map { |text| [text.bytesize].pack("n") + text.b }
      ([pairs.size].pack("n") + fields.join).b
    end

    def assert_corrupt(message, &)
      error = assert_raises(IOStreams::Errors::Corrupt, &)

      assert_instance_of IOStreams::Errors::StreamFailure, error
      assert_equal message, error.message
    end

    describe ".new" do
      it "serializes the pairs in the order of the bytes of their keys" do
        context = IOStreams::Encrypted::Context.new("tenant" => "42", "purpose" => "export")

        assert_equal serialized(%w[purpose export], %w[tenant 42]), context.serialize
        assert_equal({"purpose" => "export", "tenant" => "42"}, context.to_h)
        assert_equal %w[purpose tenant], context.to_h.keys
      end

      it "orders upper case before lower case, and by the bytes of UTF-8 rather than of UTF-16" do
        # U+FFFD is EF BF BD in UTF-8 and U+1F600 is F0 9F 98 80, while in UTF-16 U+1F600 starts with D83D.
        context = IOStreams::Encrypted::Context.new("\u{1F600}" => "1", "apple" => "2", "\u{FFFD}" => "3", "Zone" => "4")

        assert_equal ["Zone", "apple", "\u{FFFD}", "\u{1F600}"], context.to_h.keys
      end

      it "serializes the encryption context of a message of AWS's test vectors as the SDK did" do
        context = IOStreams::Encrypted::Context.new(AwsVector::CONTEXT.to_a.reverse.to_h)

        assert_equal AwsVector::SERIALIZED_CONTEXT.unpack1("H*"), context.serialize.unpack1("H*")
      end

      it "serializes an empty context as no bytes" do
        context = IOStreams::Encrypted::Context.new

        assert_equal "".b, context.serialize
        assert_predicate context, :empty?
        assert_equal({}, context.to_h)
      end

      it "converts text in another encoding to UTF-8" do
        context = IOStreams::Encrypted::Context.new("café".encode("ISO-8859-1") => "naïve".encode("ISO-8859-1"))

        assert_equal({"café" => "naïve"}, context.to_h)
        assert_equal Encoding::UTF_8, context.to_h.keys.first.encoding
        assert_equal serialized(%w[café naïve]), context.serialize
      end

      it "reads binary as the bytes of UTF-8 text" do
        context = IOStreams::Encrypted::Context.new("café".b => "naïve".b)

        assert_equal({"café" => "naïve"}, context.to_h)
        assert_equal Encoding::UTF_8, context.to_h.values.first.encoding
        assert_equal serialized(%w[café naïve]), context.serialize
      end

      it "holds frozen pairs and a frozen serialization, and does not freeze the Strings supplied" do
        key     = +"tenant"
        context = IOStreams::Encrypted::Context.new(key => +"42")

        assert_predicate context, :frozen?
        assert_predicate context.to_h, :frozen?
        assert(context.to_h.all? { |pair_key, value| pair_key.frozen? && value.frozen? })
        assert_predicate context.serialize, :frozen?
        assert_equal Encoding::BINARY, context.serialize.encoding
        refute_predicate key, :frozen?
      end

      it "raises ArgumentError for pairs that are not a Hash" do
        error = assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new([%w[a b]]) }

        assert_equal "An encryption context must be a Hash of Strings, not a Array", error.message
      end

      it "raises ArgumentError for a key or a value that is not a String" do
        error = assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new(tenant: "42") }

        assert_equal "A key of an encryption context must be a String, not a Symbol", error.message

        error = assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new("tenant" => 42) }

        assert_equal "The value of \"tenant\" of an encryption context must be a String, not a Integer", error.message
      end

      it "raises ArgumentError for text that is not valid UTF-8" do
        assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new("\xFF" => "a") }
        assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new("a" => "\xC3".b) }
        assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new("a" => "\xC3(") }
      end

      it "raises ArgumentError for two keys of the same text" do
        error = assert_raises(ArgumentError) do
          IOStreams::Encrypted::Context.new("café" => "1", "café".encode("ISO-8859-1") => "2")
        end

        assert_equal "The encryption context holds the key \"café\" twice", error.message
      end

      it "raises ArgumentError for a key or a value longer than 65,535 bytes" do
        assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new("a" * 65_536 => "1") }
        assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new("a" => "é" * 32_768) }
      end

      it "raises ArgumentError for a context whose serialization is longer than 65,535 bytes" do
        assert IOStreams::Encrypted::Context.new("a" => "1" * 65_528)

        error = assert_raises(ArgumentError) { IOStreams::Encrypted::Context.new("a" => "1" * 65_529) }

        assert_equal "The encryption context takes 65536 bytes, more than the 65535 that a header holds", error.message
      end
    end

    describe ".parse" do
      it "parses a serialized context" do
        context = IOStreams::Encrypted::Context.parse(AwsVector::SERIALIZED_CONTEXT)

        assert_equal AwsVector::CONTEXT, context.to_h
        assert_equal Encoding::UTF_8, context.to_h.values.last.encoding
        assert_equal AwsVector::SERIALIZED_CONTEXT, context.serialize
      end

      it "round trips a context" do
        context = IOStreams::Encrypted::Context.new("b" => "", "" => "empty key", "\u0001\u0002\u0003" => "val")

        assert_equal context, IOStreams::Encrypted::Context.parse(context.serialize)
        assert_equal context.serialize, IOStreams::Encrypted::Context.parse(context.serialize).serialize
      end

      it "parses no bytes as an empty context" do
        assert_predicate IOStreams::Encrypted::Context.parse(""), :empty?
      end

      it "keeps the order of pairs that are not in the order of their keys, and serializes them back the same" do
        bytes   = serialized(%w[tenant 42], %w[Purpose export])
        context = IOStreams::Encrypted::Context.parse(bytes)

        assert_equal %w[tenant Purpose], context.to_h.keys
        assert_equal bytes, context.serialize
        assert_equal IOStreams::Encrypted::Context.new(context.to_h), context
        refute_equal bytes, IOStreams::Encrypted::Context.new(context.to_h).serialize
      end

      it "raises Corrupt for a context that holds no pairs, but is not empty" do
        assert_corrupt("The encryption context in the header holds no pairs, but is not empty") do
          IOStreams::Encrypted::Context.parse("\x00\x00")
        end
      end

      it "raises Corrupt for a context that ends within a pair" do
        bytes = serialized(%w[tenant 42])

        assert_corrupt("The encryption context in the header ends within the value of pair 1") do
          IOStreams::Encrypted::Context.parse(bytes.byteslice(0, bytes.bytesize - 1))
        end
        assert_corrupt("The encryption context in the header ends within the length of the key of pair 2") do
          IOStreams::Encrypted::Context.parse(bytes.dup.tap { |data| data.setbyte(1, 2) })
        end
        assert_corrupt("The encryption context in the header ends within its number of pairs") do
          IOStreams::Encrypted::Context.parse("\x01")
        end
      end

      it "raises Corrupt for bytes after the last pair" do
        assert_corrupt("The encryption context in the header holds more bytes after its last pair") do
          IOStreams::Encrypted::Context.parse("#{serialized(%w[tenant 42])}\x00")
        end
      end

      it "raises Corrupt for a key held twice" do
        assert_corrupt("The encryption context in the header holds the key \"tenant\" twice") do
          IOStreams::Encrypted::Context.parse(serialized(%w[tenant 42], %w[tenant 43]))
        end
      end

      it "cuts short a long key that it holds twice, since the message chooses it" do
        key = "é" * 30_000

        assert_corrupt("The encryption context in the header holds the key #{('é' * 100).inspect}... twice") do
          IOStreams::Encrypted::Context.parse(serialized([key, "1"], [key, "2"]))
        end
      end

      it "raises Corrupt for a key or a value that is not valid UTF-8" do
        assert_corrupt("The key of pair 1 of the encryption context in the header is not valid UTF-8") do
          IOStreams::Encrypted::Context.parse(serialized(["\xFF".b, "42"]))
        end
        assert_corrupt("The value of pair 2 of the encryption context in the header is not valid UTF-8") do
          IOStreams::Encrypted::Context.parse(serialized(%w[a 1], ["b", "\xC3".b]))
        end
      end
    end

    describe "#==" do
      it "compares the pairs in whichever order" do
        context = IOStreams::Encrypted::Context.new("a" => "1", "b" => "2")
        other   = IOStreams::Encrypted::Context.parse(serialized(%w[b 2], %w[a 1]))

        assert_equal context, other
        assert_equal context.hash, other.hash
        refute_equal context, IOStreams::Encrypted::Context.new("a" => "1")
        refute_equal context, context.to_h
      end
    end

    describe "#public_key" do
      it "returns the value of the key that holds the public key of a signed message, or nil" do
        context = IOStreams::Encrypted::Context.parse(serialized(%w[aws-crypto-public-key AyMb], %w[tenant 42]))

        assert_equal "AyMb", context.public_key
        assert_nil IOStreams::Encrypted::Context.new("tenant" => "42").public_key
        assert_nil IOStreams::Encrypted::Context.new.public_key
      end
    end
  end
end
