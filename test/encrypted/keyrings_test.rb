# frozen_string_literal: true

require_relative "../test_helper"

class EncryptedKeyringsTest < Minitest::Test
  # A keyring of the application's own, which answers #wrap and #unwrap.
  class PlainKeyring
    def wrap(data_key, _context)
      IOStreams::Encrypted::WrappedKey.new(provider_id: "plain", provider_info: "", ciphertext: data_key)
    end

    def unwrap(wrapped_keys, _context)
      wrapped_keys.find { |wrapped_key| wrapped_key.provider_id == "plain" }&.ciphertext
    end
  end

  describe IOStreams::Encrypted::Keyrings do
    let(:first) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "first", key: IOStreams.generate_key) }
    let(:second) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "second", key: IOStreams.generate_key) }

    describe "IOStreams.register_keyring" do
      it "registers a keyring by a Symbol or a String name, returning it" do
        with_keyrings({}) do
          assert_same first, IOStreams.register_keyring(:default, first)
          assert_same second, IOStreams.register_keyring("archive", second)

          assert_equal [first], IOStreams::Encrypted::Keyrings.for_writing(nil)
          assert_equal [second], IOStreams::Encrypted::Keyrings.for_writing("archive")
          assert_equal [second], IOStreams::Encrypted::Keyrings.for_writing(:archive)
        end
      end

      it "replaces the keyring that the name had" do
        with_keyrings(default: first) do
          IOStreams.register_keyring(:default, second)

          assert_equal [second], IOStreams::Encrypted::Keyrings.for_writing(:default)
        end
      end

      it "registers a keyring of the application's own" do
        keyring = PlainKeyring.new

        with_keyrings(plain: keyring) do
          assert_equal [keyring], IOStreams::Encrypted::Keyrings.for_reading(nil)
        end
      end

      it "raises for a name that is not a Symbol or a String, or is empty" do
        [nil, 1, "", :""].each do |name|
          assert_raises(ArgumentError) { IOStreams.register_keyring(name, first) }
        end
      end

      it "raises for a keyring that does not answer #wrap and #unwrap" do
        error = assert_raises(ArgumentError) { IOStreams.register_keyring(:default, "secret") }

        assert_equal "A keyring must answer #wrap and #unwrap, see IOStreams.register_keyring: String does not", error.message
        assert_raises(ArgumentError) { IOStreams.register_keyring(:default, nil) }
      end

      it "holds a frozen registry" do
        assert_predicate IOStreams::Encrypted::Keyrings.instance_variable_get(:@registered), :frozen?
      end
    end

    describe "IOStreams.keyring" do
      it "builds a keyring of a type by its Symbol or its String name" do
        assert_instance_of IOStreams::Encrypted::Keyrings::RawAes,
                           IOStreams.keyring("raw_aes", namespace: "acme", name: "a", key: IOStreams.generate_key)
      end

      it "raises for an unknown type, naming those that are built in" do
        error = assert_raises(ArgumentError) { IOStreams.keyring(:vault, address: "https://vault") }

        assert_equal "Unknown type of keyring :vault. Types of keyring: :raw_aes, :symmetric_encryption, :aws_kms", error.message
      end
    end

    describe ".for_writing" do
      it "is the keyring registered as :default without the option" do
        with_keyrings(default: first, archive: second) do
          assert_equal [first], IOStreams::Encrypted::Keyrings.for_writing(nil)
        end
      end

      it "is each keyring of an Array of names, each once" do
        with_keyrings(default: first, archive: second, also: first) do
          assert_equal [first, second], IOStreams::Encrypted::Keyrings.for_writing([:default, "archive", :also, :default])
        end
      end

      it "is a keyring supplied itself" do
        with_keyrings({}) do
          assert_equal [first], IOStreams::Encrypted::Keyrings.for_writing(first)
        end
      end

      it "raises for a name that is not registered, naming those that are" do
        with_keyrings(default: first) do
          error = assert_raises(ArgumentError) { IOStreams::Encrypted::Keyrings.for_writing(:audit) }

          assert_equal "No keyring is registered as :audit: register one with IOStreams.register_keyring(:audit, keyring). " \
                       "Registered: :default.", error.message
        end
        with_keyrings({}) do
          error = assert_raises(ArgumentError) { IOStreams::Encrypted::Keyrings.for_writing(nil) }

          assert_equal "No keyring is registered as :default: register one with IOStreams.register_keyring(:default, " \
                       "keyring). No keyrings are registered.", error.message
        end
      end

      it "raises for an empty Array, or an Array that holds a keyring rather than its name" do
        with_keyrings(default: first) do
          assert_raises(ArgumentError) { IOStreams::Encrypted::Keyrings.for_writing([]) }
          error = assert_raises(ArgumentError) { IOStreams::Encrypted::Keyrings.for_writing([:default, second]) }

          assert_includes error.message, "not a IOStreams::Encrypted::Keyrings::RawAes"
        end
      end

      it "raises for an option that is not a name, an Array or a keyring" do
        error = assert_raises(ArgumentError) { IOStreams::Encrypted::Keyrings.for_writing(42) }

        assert_equal "The keyring option must be the name of a registered keyring, an Array of names, or a keyring, which " \
                     "answers #wrap and #unwrap, not a Integer", error.message
      end
    end

    describe ".for_reading" do
      it "is every registered keyring without the option, each once" do
        with_keyrings(default: first, archive: second, next: second) do
          assert_equal [first, second], IOStreams::Encrypted::Keyrings.for_reading(nil)
        end
      end

      it "is only the keyrings that the option names" do
        with_keyrings(default: first, archive: second) do
          assert_equal [second], IOStreams::Encrypted::Keyrings.for_reading(:archive)
          assert_equal [second, first], IOStreams::Encrypted::Keyrings.for_reading(%w[archive default])
        end
      end

      it "raises without the option when no keyring is registered" do
        with_keyrings({}) do
          error = assert_raises(ArgumentError) { IOStreams::Encrypted::Keyrings.for_reading(nil) }

          assert_equal "No keyrings are registered to read encrypted data with: register one with " \
                       "IOStreams.register_keyring, or supply one with the keyring option", error.message
        end
      end
    end

    describe ".identity" do
      it "names a key of a built-in type as its type describes it" do
        wrapped = first.wrap(Random.bytes(32), IOStreams::Encrypted::Context.new)

        assert_equal "the raw AES key \"first\" of namespace \"acme\"", IOStreams::Encrypted::Keyrings.identity(wrapped)
      end

      it "names any other key by its provider ID, and its provider information when it is text" do
        text   = IOStreams::Encrypted::WrappedKey.new(provider_id: "vault", provider_info: "transit/keys/files", ciphertext: "")
        binary = IOStreams::Encrypted::WrappedKey.new(provider_id: "vault", provider_info: "\x00\x01".b, ciphertext: "")
        long   = IOStreams::Encrypted::WrappedKey.new(provider_id: "x" * 200, provider_info: "", ciphertext: "")

        assert_equal "the key of provider \"vault\" with provider information \"transit/keys/files\"",
                     IOStreams::Encrypted::Keyrings.identity(text)
        assert_equal "the key of provider \"vault\"", IOStreams::Encrypted::Keyrings.identity(binary)
        assert_equal "the key of provider #{('x' * 100).inspect}...", IOStreams::Encrypted::Keyrings.identity(long)
      end
    end
  end
end
