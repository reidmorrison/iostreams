# frozen_string_literal: true

require_relative "../test_helper"

class EncryptedRawAesTest < Minitest::Test
  describe IOStreams::Encrypted::Keyrings::RawAes do
    let(:key) { IOStreams.generate_key }
    let(:keyring) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: key) }
    let(:data_key) { Random.bytes(32) }
    let(:context) { IOStreams::Encrypted::Context.new("tenant" => "42", "purpose" => "export") }

    describe "IOStreams.generate_key" do
      it "returns 32 random bytes as Base64, 44 characters" do
        keys = Array.new(3) { IOStreams.generate_key }

        keys.each do |generated|
          assert_equal 44, generated.size
          assert_equal 32, generated.unpack1("m0").bytesize
        end
        assert_equal 3, keys.uniq.size
      end
    end

    describe "#wrap" do
      it "wraps the data key as the raw AES keyring of the AWS Encryption SDKs does" do
        wrapped = keyring.wrap(data_key, context)

        assert_instance_of IOStreams::Encrypted::WrappedKey, wrapped
        assert_equal "acme", wrapped.provider_id
        # The name of the key, the length of the tag in bits and of the IV in bytes, then the IV.
        info = wrapped.provider_info

        assert_equal "files-2026-12".b + [128, 12].pack("NN"), info.byteslice(0, info.bytesize - 12)
        assert_equal 48, wrapped.ciphertext.bytesize

        # AES-256-GCM with the IV, and the serialized encryption context as associated data.
        cipher           = OpenSSL::Cipher.new("aes-256-gcm").decrypt
        cipher.key       = key.unpack1("m0")
        cipher.iv        = info.byteslice(-12, 12)
        cipher.auth_tag  = wrapped.ciphertext.byteslice(32, 16)
        cipher.auth_data = context.serialize

        assert_equal data_key, cipher.update(wrapped.ciphertext.byteslice(0, 32)) + cipher.final
      end

      it "uses a new IV for each data key" do
        ivs = Array.new(3) { keyring.wrap(data_key, context).provider_info.byteslice(-12, 12) }

        assert_equal 3, ivs.uniq.size
      end
    end

    describe "#unwrap" do
      let(:wrapped) { keyring.wrap(data_key, context) }
      let(:other_key) { IOStreams::Encrypted::WrappedKey.new(provider_id: "aws-kms", provider_info: "arn:aws:kms:x", ciphertext: Random.bytes(48)) }

      it "unwraps the data key that it wrapped, among those of other keyrings" do
        assert_equal data_key, keyring.unwrap([other_key, wrapped], context)
      end

      it "unwraps a data key that another keyring of the same namespace, name and key wrapped" do
        copy = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: key)

        assert_equal data_key, copy.unwrap([wrapped], context)
      end

      it "answers nil for a data key of another namespace or name, without trying it" do
        assert_nil IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2025-06", key: key).unwrap([wrapped], context)
        assert_nil IOStreams.keyring(:raw_aes, namespace: "other", name: "files-2026-12", key: key).unwrap([wrapped], context)
        assert_nil keyring.unwrap([other_key], context)
      end

      it "answers nil for its own name with other key material" do
        other = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: IOStreams.generate_key)

        assert_nil other.unwrap([wrapped], context)
      end

      it "answers nil for another encryption context, or a changed wrapped data key" do
        assert_nil keyring.unwrap([wrapped], IOStreams::Encrypted::Context.new("tenant" => "43", "purpose" => "export"))

        ciphertext = wrapped.ciphertext.dup
        ciphertext.setbyte(0, ciphertext.getbyte(0) ^ 1)
        changed = IOStreams::Encrypted::WrappedKey.new(provider_id: "acme", provider_info: wrapped.provider_info, ciphertext: ciphertext)

        assert_nil keyring.unwrap([changed], context)
      end

      it "unwraps the next wrapped data key of its own when one does not unwrap" do
        other   = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: IOStreams.generate_key)
        foreign = other.wrap(Random.bytes(32), context)

        assert_equal data_key, keyring.unwrap([foreign, wrapped], context)
      end
    end

    describe ".new" do
      it "takes only the Base64 text of 32 bytes, never showing the key in its message" do
        [Random.bytes(16), Random.bytes(24), Random.bytes(33)].each do |bytes|
          error = assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "a", key: [bytes].pack("m0")) }

          assert_equal "The key of a raw AES keyring must be the Base64 text of 32 random bytes, such as " \
                       "IOStreams.generate_key returns, not the Base64 text of #{bytes.bytesize} bytes", error.message
        end
      end

      it "raises for a key that is not Base64, such as the 32 bytes themselves" do
        bytes = Random.bytes(32)
        [bytes, "not base64!", "#{IOStreams.generate_key}\n"].each do |text|
          error = assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "a", key: text) }

          assert_match(/not text that is not Base64\z/, error.message)
        end
        error = assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "a", key: nil) }

        assert_match(/not a NilClass\z/, error.message)
      end

      it "raises for a namespace or a name that is empty, or not UTF-8 text" do
        assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "", name: "a", key: key) }
        assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "", key: key) }
        assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: :acme, name: "a", key: key) }
        error = assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "\xFF".b, key: key) }

        assert_equal "The name of a raw AES keyring must be UTF-8 text that is not empty: \"\\xFF\"", error.message
      end

      it "raises for a namespace of AWS KMS keys" do
        error = assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "aws-kms", name: "a", key: key) }

        assert_includes error.message, "cannot start with \"aws-kms\""
      end

      it "raises for a missing or unknown argument" do
        assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "acme", key: key) }
        assert_raises(ArgumentError) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "a", key: key, size: 32) }
      end
    end

    describe "#inspect" do
      it "shows the namespace and name, never the key" do
        assert_equal "#<IOStreams::Encrypted::Keyrings::RawAes namespace=\"acme\" name=\"files-2026-12\">", keyring.inspect
        assert_equal keyring.inspect, keyring.to_s
        refute_includes keyring.inspect, key
      end

      it "does not show the key in the inspect of a path" do
        path = IOStreams.path("people.csv.encrypted").option(:encrypted, keyring: keyring)

        refute_includes path.inspect, key
        assert_includes path.inspect, "namespace=\"acme\""
      end
    end

    it "is frozen, with every value within it, so that a registry of keyrings is shareable" do
      assert_predicate keyring, :frozen?
      assert Ractor.shareable?(keyring) if defined?(Ractor)
    end

    describe ".identity" do
      it "names the namespace and name of the key of a wrapped data key of a raw AES keyring" do
        assert_equal "the raw AES key \"files-2026-12\" of namespace \"acme\"",
                     IOStreams::Encrypted::Keyrings::RawAes.identity(keyring.wrap(data_key, context))
      end

      it "cuts short a long namespace and name, which anyone who writes a message chooses" do
        info    = ("n" * 300).b + [128, 12].pack("NN") + ("i" * 12)
        wrapped = IOStreams::Encrypted::WrappedKey.new(provider_id: "s" * 300, provider_info: info, ciphertext: "")

        assert_equal "the raw AES key #{('n' * 100).inspect}... of namespace #{('s' * 100).inspect}...",
                     IOStreams::Encrypted::Keyrings::RawAes.identity(wrapped)
      end

      it "answers nil for another wrapped data key" do
        other = IOStreams::Encrypted::WrappedKey.new(provider_id: "aws-kms", provider_info: "arn:aws:kms:x", ciphertext: "")

        assert_nil IOStreams::Encrypted::Keyrings::RawAes.identity(other)
      end
    end
  end
end
