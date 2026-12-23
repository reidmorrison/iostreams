# frozen_string_literal: true

require_relative "../test_helper"
require_relative "messages"

class EncryptedSignatureTest < Minitest::Test
  describe IOStreams::Encrypted::Signature do
    let(:signing_key) { EncryptedMessages.new_signing_key }
    let(:public_key) { EncryptedMessages.public_key_of(signing_key) }
    let(:data) { Random.bytes(1000) }

    def signature(public_key = self.public_key)
      IOStreams::Encrypted::Signature.new(public_key)
    end

    it "verifies a signature over the bytes that it hashed, in any number of parts" do
      signed = signing_key.sign("SHA384", data)

      assert_nil signature.update(data).verify(signed)
      parts = signature
      data.bytes.each_slice(7) { |part| parts.update(part.pack("C*")) }

      assert_nil parts.verify(signed)
      assert_nil signature.verify(signing_key.sign("SHA384", ""))
    end

    it "verifies a signature by the public key of either parity of its y" do
      prefixes = Array.new(40) { EncryptedMessages.new_signing_key }.group_by do |key|
        EncryptedMessages.public_key_of(key).unpack1("m0").getbyte(0)
      end

      assert_equal [2, 3], prefixes.keys.sort
      prefixes.each_value do |keys|
        key = keys.first

        assert_nil signature(EncryptedMessages.public_key_of(key)).update(data).verify(key.sign("SHA384", data))
      end
    end

    it "verifies the signature of a message that Python's AWS Encryption SDK wrote" do
      message = File.binread(File.join(__dir__, "..", "files", "text_signed.txt.encrypted"))
      body    = EncryptedMessages.body_end(message, 4096)
      footer  = IOStreams::Encrypted::Footer.read(StringIO.new(message.byteslice(body..)))
      key     = EncryptedMessages.header(message).context.public_key

      assert_nil signature(key).update(message.byteslice(0, body)).verify(footer.signature)
      assert_raises(IOStreams::Errors::Corrupt) { signature(key).update(message.byteslice(1, body - 1)).verify(footer.signature) }
    end

    it "raises Corrupt for a signature that does not verify, without the exception of the library" do
      signed = signing_key.sign("SHA384", data)
      other  = EncryptedMessages.new_signing_key
      flipped = signed.dup.tap { |bytes| bytes.setbyte(20, bytes.getbyte(20) ^ 1) }

      [
        [data.byteslice(1..), signed], [data, flipped], [data, other.sign("SHA384", data)], [data, ""],
        [data, "\x30\x00".b], [data, Random.bytes(103)], [data, signed + "\x00".b]
      ].each do |hashed, signed_data|
        error = assert_raises(IOStreams::Errors::StreamFailure) { signature.update(hashed).verify(signed_data) }

        assert_kind_of IOStreams::Errors::Corrupt, error
        assert_equal "The encrypted data was changed or damaged: the signature in its footer does not verify with the " \
                     "public key in its encryption context", error.message
      end
    end

    it "raises Corrupt for a public key that is not the Base64 text of a compressed point of P-384" do
      compressed = public_key.unpack1("m0")
      other      = OpenSSL::PKey::EC.generate("prime256v1").public_key.to_octet_string(:uncompressed)
      # x of 48 bytes of 0xFF is more than the prime of the curve, and x of 1 is not that of a point of it.
      [
        "not Base64!", "", "#{public_key}=", [signing_key.public_key.to_octet_string(:uncompressed)].pack("m0"),
        ["\x02#{other.byteslice(1, 32)}".b].pack("m0"), ["\x02#{"\xFF" * 48}".b].pack("m0"),
        ["\x03#{"\x00" * 47}\x01".b].pack("m0"), ["\x05#{compressed.byteslice(1..)}".b].pack("m0"), "é" * 68
      ].each do |public_key|
        error = assert_raises(IOStreams::Errors::StreamFailure) { signature(public_key) }

        assert_kind_of IOStreams::Errors::Corrupt, error
        assert_equal "The public key \"aws-crypto-public-key\" in the encryption context of the encrypted data is not " \
                     "the Base64 text of a compressed point of the curve P-384: #{IOStreams::Encrypted.quote(public_key)}",
                     error.message
      end
    end

    it "cuts short a long public key in the message of its failure" do
      error = assert_raises(IOStreams::Errors::Corrupt) { signature("A" * 300) }

      assert_includes error.message, "#{('A' * 100).inspect}..."
    end

    it "uses the JDK on JRuby, and OpenSSL otherwise" do
      expected = defined?(JRuby) ? IOStreams::Encrypted::Signature::Jdk : IOStreams::Encrypted::Signature::Openssl

      assert_equal expected, IOStreams::Encrypted::Signature::LIBRARY
    end

    describe IOStreams::Encrypted::Signature::Input do
      it "hands on what it reads, once the signature has hashed it" do
        input  = signature.input(StringIO.new(data))
        read   = String.new(encoding: Encoding::BINARY)
        while (part = input.read(300))
          read << part
        end

        assert_equal data, read
        assert_nil input.read(1)
      end

      it "hashes only what it reads" do
        signed = signing_key.sign("SHA384", data.byteslice(0, 600))
        sig    = signature
        input  = sig.input(StringIO.new(data))
        input.read(400)
        input.read(200)

        assert_nil sig.verify(signed)
      end
    end
  end
end
