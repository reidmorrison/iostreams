# frozen_string_literal: true

require_relative "../test_helper"

class EncryptedFooterTest < Minitest::Test
  describe IOStreams::Encrypted::Footer do
    let(:signature) { Random.bytes(103) }

    def read(data)
      IOStreams::Encrypted::Footer.read(StringIO.new(data))
    end

    it "reads the signature that follows its length, and nothing after it" do
      input  = StringIO.new("#{[103].pack('n')}#{signature}more".b)
      footer = IOStreams::Encrypted::Footer.read(input)

      assert_equal signature, footer.signature
      assert_equal Encoding::BINARY, footer.signature.encoding
      assert_predicate footer, :frozen?
      assert_predicate footer.signature, :frozen?
      assert_equal "more", input.read
    end

    it "reads a signature of no bytes" do
      assert_equal "".b, read("\x00\x00").signature
    end

    it "raises Corrupt when the data ends before the footer" do
      error = assert_raises(IOStreams::Errors::StreamFailure) { read("") }

      assert_kind_of IOStreams::Errors::Corrupt, error
      assert_equal "The encrypted data ends after its final frame, without the footer that holds its signature: it was " \
                   "cut short", error.message
    end

    it "raises Corrupt when the data ends within the footer" do
      error = assert_raises(IOStreams::Errors::Corrupt) { read("\x00") }

      assert_equal "The encrypted data ends within the length of the signature in its footer", error.message
      ["#{[103].pack('n')}#{signature.byteslice(0, 102)}", [103].pack("n")].each do |data|
        error = assert_raises(IOStreams::Errors::Corrupt) { read(data) }

        assert_equal "The encrypted data ends within the signature in its footer", error.message
      end
    end
  end
end
