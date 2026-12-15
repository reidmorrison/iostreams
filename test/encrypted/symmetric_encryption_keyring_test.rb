# frozen_string_literal: true

require_relative "../test_helper"
require_relative "messages"
require "open3"
require "rbconfig"
require "tmpdir"

class EncryptedSymmetricEncryptionKeyringTest < Minitest::Test
  # A keyring that wraps each data key as the gem encrypts a value of the application's, such as an attribute of a
  # record, so that a message holds the gem's ciphertext of its data key, which anyone who obtains such a
  # ciphertext of a value that they know could write.
  class ValueKeyring
    def initialize(suffix = "".b)
      @suffix = suffix
    end

    def wrap(data_key, _context)
      ciphertext = SymmetricEncryption.cipher.binary_encrypt(data_key + @suffix, random_iv: true, header: true)
      IOStreams::Encrypted::WrappedKey.new(provider_id: "symmetric-encryption", provider_info: "0", ciphertext: ciphertext)
    end

    def unwrap(_wrapped_keys, _context)
      nil
    end
  end

  describe IOStreams::Encrypted::Keyrings::SymmetricEncryption do
    let(:keyring) { IOStreams.keyring(:symmetric_encryption) }
    let(:data_key) { Random.bytes(32) }
    let(:context) { IOStreams::Encrypted::Context.new("tenant" => "42") }
    let(:raw_aes) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: IOStreams.generate_key) }
    # The bytes that follow each data key that the keyring encrypts, which every file that it wrapped holds.
    let(:marker) { "\xFF\xFEIOStreams key\x00".b }

    # Returns [SymmetricEncryption::Cipher] a cipher of the supplied version, with a new random key, or the supplied one.
    def cipher(version, key: Random.bytes(32))
      SymmetricEncryption::Cipher.new(cipher_name: "aes-256-cbc", key: key, iv: Random.bytes(16), version: version)
    end

    # Runs the block with the supplied primary and secondary ciphers configured, and then those that were before.
    def with_ciphers(primary, secondary = [])
      before_primary   = SymmetricEncryption.cipher
      before_secondary = SymmetricEncryption.secondary_ciphers
      SymmetricEncryption.cipher            = primary
      SymmetricEncryption.secondary_ciphers = secondary
      yield
    ensure
      SymmetricEncryption.cipher            = before_primary
      SymmetricEncryption.secondary_ciphers = before_secondary
    end

    # Returns [SymmetricEncryption::Cipher] a cipher of aes-256-gcm, which symmetric-encryption 4.6 encrypts, but does
    # not decrypt, since it does not keep its tag.
    def gcm_cipher
      if SymmetricEncryption::VERSION.to_i >= 5
        skip("symmetric-encryption #{SymmetricEncryption::VERSION} decrypts aes-256-gcm")
      end

      SymmetricEncryption::Cipher.new(cipher_name: "aes-256-gcm", key: Random.bytes(32), iv: Random.bytes(12), version: 7)
    end

    # Returns [IOStreams::Errors::StreamFailure] what reading the message raised, after checking that it handed on no
    # plaintext.
    def read_failure(message, **options)
      handed_on, error = EncryptedMessages.read(message, **options)

      assert_equal "", handed_on
      assert_instance_of IOStreams::Errors::StreamFailure, error
      error
    end

    describe "#wrap" do
      it "encrypts the data key with the gem's primary cipher, which the gem decrypts" do
        wrapped = keyring.wrap(data_key, context)

        assert_instance_of IOStreams::Encrypted::WrappedKey, wrapped
        assert_equal "symmetric-encryption", wrapped.provider_id
        assert_equal "0".b, wrapped.provider_info

        encoded = SymmetricEncryption.cipher.encode(wrapped.ciphertext)

        assert_equal data_key + marker, SymmetricEncryption.decrypt(encoded).b
      end

      it "writes the gem's header, which names the version of the cipher, with a random IV and no compression" do
        with_ciphers(cipher(3)) do
          wrapped = keyring.wrap(data_key, context)
          header  = SymmetricEncryption.header(SymmetricEncryption.cipher.encode(wrapped.ciphertext))

          assert_equal "3".b, wrapped.provider_info
          assert_equal 3, header.version
          assert_equal 16, header.iv.bytesize
          refute_predicate header, :compressed?
          assert_nil header.key
        end
      end

      it "uses a new IV for each data key, never the cipher's own" do
        ivs = Array.new(3) do
          wrapped = keyring.wrap(data_key, context)
          SymmetricEncryption.header(SymmetricEncryption.cipher.encode(wrapped.ciphertext)).iv
        end

        assert_equal 3, ivs.uniq.size
        refute_includes ivs, SymmetricEncryption.cipher.iv
      end

      it "raises, rather than wrap a data key that the gem does not decrypt" do
        keyring

        with_ciphers(gcm_cipher) do
          assert_raises(ArgumentError) { keyring.wrap(data_key, context) }
        end
      end

      it "wraps with the primary cipher of the moment" do
        wrapped = with_ciphers(cipher(5)) { keyring.wrap(data_key, context) }

        assert_equal "5".b, wrapped.provider_info
      end

      it "raises the gem's error when it has no cipher configured, tagged as MissingKey, as #unwrap does" do
        keyring

        with_ciphers(nil) do
          error = assert_raises(SymmetricEncryption::ConfigError) { keyring.wrap(data_key, context) }

          assert_kind_of IOStreams::Errors::MissingKey, error
        end
      end
    end

    describe "#unwrap" do
      let(:wrapped) { keyring.wrap(data_key, context) }

      it "unwraps the data key that it wrapped, among those of other keyrings" do
        kms = IOStreams::Encrypted::WrappedKey.new(provider_id: "aws-kms", provider_info: "arn:aws:kms:x", ciphertext: Random.bytes(48))

        unwrapped = keyring.unwrap([kms, raw_aes.wrap(Random.bytes(32), context), wrapped], context)

        assert_equal data_key, unwrapped
        assert_equal Encoding::BINARY, unwrapped.encoding
        assert_predicate unwrapped, :frozen?
      end

      it "unwraps with the cipher of the version that wrapped it, a secondary cipher once the primary is another" do
        version2 = cipher(2)
        wrapped  = with_ciphers(version2) { keyring.wrap(data_key, context) }

        with_ciphers(cipher(3), [version2]) do
          assert_equal data_key, keyring.unwrap([wrapped], context)
        end
      end

      it "answers nil for the version of a cipher that is not configured" do
        wrapped = with_ciphers(cipher(2)) { keyring.wrap(data_key, context) }

        with_ciphers(cipher(3)) do
          assert_nil keyring.unwrap([wrapped], context)
        end
      end

      it "answers nil for a cipher of the same version with other key material" do
        wrapped = with_ciphers(cipher(2)) { keyring.wrap(data_key, context) }

        with_ciphers(cipher(2)) do
          assert_nil keyring.unwrap([wrapped], context)
        end
      end

      it "answers nil for the wrapped data keys of other providers" do
        assert_nil keyring.unwrap([raw_aes.wrap(data_key, context)], context)
        assert_nil keyring.unwrap([], context)
      end

      it "answers nil for a ciphertext that the gem does not decrypt to a data key, rather than raising" do
        encrypt     = ->(value, **options) { SymmetricEncryption.cipher.binary_encrypt(value, random_iv: true, header: true, **options) }
        compressed  = wrapped.ciphertext.dup
        compressed.setbyte(5, compressed.getbyte(5) | 0x80)
        ciphertexts = [
          "", "@EnC", "@EnC\x00".b, Random.bytes(48), Random.bytes(72), compressed,
          encrypt.call("a short value"), encrypt.call(Random.bytes(33)), encrypt.call(data_key, compress: true)[0, 40],
          encrypt.call(data_key), encrypt.call(data_key + Random.bytes(16)), encrypt.call(Random.bytes(16) + data_key + marker)
        ]

        ciphertexts.each do |ciphertext|
          changed = IOStreams::Encrypted::WrappedKey.new(provider_id: "symmetric-encryption", provider_info: "0", ciphertext: ciphertext)

          assert_nil keyring.unwrap([changed], context), ciphertext.inspect
        end
      end

      it "answers nil for a header that names a key, a cipher or compression, or no IV, which the gem obeys" do
        field  = ->(value) { [value.bytesize].pack("v") + value.b }
        header = ->(flags, *fields) { "@EnC".b + 0.chr + flags.chr + fields.map(&field).join }
        seal   = lambda do |name, key, iv|
          cipher     = OpenSSL::Cipher.new(name).encrypt
          cipher.key = key
          cipher.iv  = iv
          cipher.update(data_key + marker) + cipher.final
        end
        iv = Random.bytes(16)
        # The gem's ciphertext of a value that someone knows, such as an encrypted attribute, as the key of the data.
        known       = "0123456789abcdef"
        leaked      = SymmetricEncryption.cipher.binary_encrypt(known, random_iv: true, header: true)
        with_key    = header.call(0x60, iv, leaked) + seal.call("aes-128-cbc", known, iv)
        # Another cipher, with the cipher's own key.
        with_cipher = header.call(0x50, iv, "aes-128-cfb") + seal.call("aes-128-cfb", "1234567890ABCDEF", iv)
        compressed  = SymmetricEncryption.cipher.binary_encrypt(data_key + marker, random_iv: true, compress: true, header: true)
        static_iv   = SymmetricEncryption.cipher.binary_encrypt(data_key + marker, random_iv: false, header: true)

        [with_key, with_cipher, compressed, static_iv].each_with_index do |ciphertext, index|
          gem_header = SymmetricEncryption::Header.new
          gem_header.parse(ciphertext.dup)

          assert_equal data_key + marker, gem_header.cipher.binary_decrypt(ciphertext.dup).b, "the gem decrypts #{index}"

          forged = IOStreams::Encrypted::WrappedKey.new(provider_id: "symmetric-encryption", provider_info: "0", ciphertext: ciphertext)

          assert_nil keyring.unwrap([forged], context), "ciphertext #{index}"
        end
      end

      it "answers nil for a header that nests the gem's headers, rather than exhausting the stack" do
        nested = SymmetricEncryption.cipher.binary_encrypt(data_key, header: false)
        nested = "@EnC".b + 0.chr + 0x20.chr + [nested.bytesize].pack("v") + nested while nested.bytesize + 8 <= 65_535
        forged = IOStreams::Encrypted::WrappedKey.new(provider_id: "symmetric-encryption", provider_info: "0", ciphertext: nested)

        assert_nil keyring.unwrap([forged], context)
        assert_nil Fiber.new { keyring.unwrap([forged], context) }.resume
      end

      it "answers nil, or a data key, for a wrapped data key with any byte changed, never raising" do
        ciphertext = wrapped.ciphertext
        ciphertext.bytesize.times do |offset|
          [0x01, 0x80, 0xFF].each do |bits|
            changed = ciphertext.dup
            changed.setbyte(offset, changed.getbyte(offset) ^ bits)
            changed = IOStreams::Encrypted::WrappedKey.new(provider_id: "symmetric-encryption", provider_info: "0", ciphertext: changed)

            unwrapped = keyring.unwrap([changed], context)

            assert(unwrapped.nil? || unwrapped.bytesize == 32, "offset #{offset}, bits #{bits}: #{unwrapped.inspect}")
          end
        end
      end

      it "unwraps the next wrapped data key of its own when one does not unwrap" do
        other = with_ciphers(cipher(0)) { keyring.wrap(Random.bytes(32), context) }

        assert_equal data_key, keyring.unwrap([other, wrapped], context)
      end

      it "raises the gem's error when it has no cipher configured, tagged as MissingKey" do
        wrapped

        with_ciphers(nil) do
          error = assert_raises(SymmetricEncryption::ConfigError) { keyring.unwrap([wrapped], context) }

          assert_kind_of IOStreams::Errors::MissingKey, error
        end
      end
    end

    describe "IOStreams.keyring" do
      it "builds a keyring by the Symbol or the String name of its type" do
        assert_instance_of IOStreams::Encrypted::Keyrings::SymmetricEncryption, IOStreams.keyring(:symmetric_encryption)
        assert_instance_of IOStreams::Encrypted::Keyrings::SymmetricEncryption, IOStreams.keyring("symmetric_encryption")
      end

      it "raises for any argument" do
        error = assert_raises(ArgumentError) { IOStreams.keyring(:symmetric_encryption, version: 2) }

        assert_equal "A Symmetric Encryption keyring takes no arguments, since it wraps with the primary cipher that the " \
                     "symmetric-encryption gem is configured with: :version", error.message
        assert_raises(ArgumentError) { IOStreams.keyring(:symmetric_encryption, version: 2, cipher_name: "aes-256-cbc") }
      end

      it "raises the gem's error when it has no cipher configured" do
        with_ciphers(nil) do
          assert_raises(SymmetricEncryption::ConfigError) { IOStreams.keyring(:symmetric_encryption) }
        end
      end

      it "raises when the gem does not decrypt what its primary cipher encrypts" do
        with_ciphers(gcm_cipher) do
          error = assert_raises(ArgumentError) { IOStreams.keyring(:symmetric_encryption) }

          assert_equal "The primary cipher of Symmetric Encryption, of version 7, does not decrypt the data key that it " \
                       "encrypts, so that no file that it wraps could be read: configure a cipher that the " \
                       "symmetric-encryption gem decrypts, such as aes-256-cbc", error.message
        end
      end

      it "raises LoadError when the gem is not installed" do
        missing = ->(*) { raise(LoadError, "Please install the gem 'symmetric-encryption'") }

        IOStreams::Utils.stub(:load_soft_dependency, missing) do
          assert_raises(LoadError) { IOStreams.keyring(:symmetric_encryption) }
        end
      end

      it "loads the gem only when a keyring is built" do
        script = <<~RUBY
          require "iostreams"
          wrapped = IOStreams::Encrypted::WrappedKey.new(provider_id: "symmetric-encryption", provider_info: "3", ciphertext: "")
          puts IOStreams::Encrypted::Keyrings.identity(wrapped)
          puts defined?(::SymmetricEncryption::Cipher).inspect
          begin
            IOStreams.keyring(:symmetric_encryption)
          rescue SymmetricEncryption::ConfigError
            # No cipher is configured in the new process.
            puts "loaded"
          end
        RUBY
        output, = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)

        assert_equal "the Symmetric Encryption cipher of version 3\nnil\nloaded\n", output
      end
    end

    describe "#inspect" do
      it "shows only its class, since the gem holds the keys" do
        assert_equal "#<IOStreams::Encrypted::Keyrings::SymmetricEncryption>", keyring.inspect
        assert_equal keyring.inspect, keyring.to_s
      end

      it "shows only its class in the inspect of a path" do
        path = IOStreams.path("people.csv.encrypted").option(:encrypted, keyring: keyring)

        assert_includes path.inspect, "#<IOStreams::Encrypted::Keyrings::SymmetricEncryption>"
        refute_includes path.inspect, "1234567890ABCDEF"
      end
    end

    it "is frozen, so that a registry of keyrings is shareable" do
      assert_predicate keyring, :frozen?
      assert Ractor.shareable?(keyring) if defined?(Ractor)
    end

    describe ".identity" do
      it "names the version of the cipher of a wrapped data key of a Symmetric Encryption keyring" do
        wrapped = with_ciphers(cipher(255)) { keyring.wrap(data_key, context) }

        assert_equal "the Symmetric Encryption cipher of version 255", IOStreams::Encrypted::Keyrings::SymmetricEncryption.identity(wrapped)
        assert_equal "the Symmetric Encryption cipher of version 255", IOStreams::Encrypted::Keyrings.identity(wrapped)
      end

      it "names no version for provider information that is not one" do
        %w[256 03 -1 three].push("").each do |info|
          wrapped = IOStreams::Encrypted::WrappedKey.new(provider_id: "symmetric-encryption", provider_info: info, ciphertext: "")

          assert_equal "a Symmetric Encryption cipher", IOStreams::Encrypted::Keyrings::SymmetricEncryption.identity(wrapped)
        end
      end

      it "answers nil for another wrapped data key" do
        assert_nil IOStreams::Encrypted::Keyrings::SymmetricEncryption.identity(raw_aes.wrap(data_key, context))
        assert_nil IOStreams::Encrypted::Keyrings::RawAes.identity(keyring.wrap(data_key, context))
      end
    end

    describe "files" do
      let(:records) { [{"name" => "Jack Jones", "login" => "jjones"}, {"name" => "Jill Smith", "login" => "jsmith"}] }

      # Returns [String] the name of a file in a new temp directory, removed after the block.
      def in_temp_dir
        Dir.mktmpdir { |dir| yield File.join(dir, "people.csv.encrypted") }
      end

      def write_records(file_name, **options)
        path = IOStreams.path(file_name)
        path.option(:encrypted, **options) unless options.empty?
        path.writer(:hash) do |io|
          records.each { |record| io << record }
        end
      end

      def read_records(file_name, **options)
        path = IOStreams.path(file_name)
        path.option(:encrypted, **options) unless options.empty?
        read = []
        path.each(:hash) { |record| read << record }
        read
      end

      it "writes and reads a file with the keyring registered as :default" do
        in_temp_dir do |file_name|
          with_keyrings(default: keyring) do
            write_records(file_name)

            assert_equal records, read_records(file_name)
          end
          wrapped_keys = EncryptedMessages.header(File.binread(file_name)).wrapped_keys

          assert_equal ["symmetric-encryption"], wrapped_keys.map(&:provider_id)
        end
      end

      it "reads a file wrapped with both it and a raw AES keyring with either alone" do
        in_temp_dir do |file_name|
          with_keyrings(symmetric_encryption: keyring, raw_aes: raw_aes) do
            write_records(file_name, keyring: %i[symmetric_encryption raw_aes])

            assert_equal records, read_records(file_name, keyring: :symmetric_encryption)
            assert_equal records, read_records(file_name, keyring: :raw_aes)
          end
          with_keyrings(default: keyring) do
            assert_equal records, read_records(file_name)
          end
          with_keyrings(default: raw_aes) do
            assert_equal records, read_records(file_name)
          end
        end
      end

      it "raises MissingKey naming the version of a cipher that is not configured" do
        message = with_ciphers(cipher(2)) { EncryptedMessages.build("name,login\n", keyrings: [keyring]) }

        with_ciphers(cipher(3)) do
          error = read_failure(message, keyring: keyring)

          assert_kind_of IOStreams::Errors::MissingKey, error
          assert_includes error.message, "which is wrapped with the Symmetric Encryption cipher of version 2: register a keyring"
        end
      end

      it "raises MissingKey naming the version of a cipher of that version with other key material" do
        message = with_ciphers(cipher(2)) { EncryptedMessages.build("name,login\n", keyrings: [keyring]) }

        with_ciphers(cipher(2)) do
          error = read_failure(message, keyring: keyring)

          assert_kind_of IOStreams::Errors::MissingKey, error
          assert_includes error.message, "the Symmetric Encryption cipher of version 2"
        end
      end

      it "raises MissingKey or Corrupt for any changed byte of its wrapped data key, never the gem's error" do
        message     = EncryptedMessages.build("name,login\nJack Jones,jjones\n", keyrings: [keyring])
        wrapped_key = EncryptedMessages.header(message).wrapped_keys.first.serialize
        start       = message.index(wrapped_key)
        kinds       = []

        wrapped_key.bytesize.times do |index|
          error = read_failure(EncryptedMessages.flip(message, start + index), keyring: keyring)
          kind  = [IOStreams::Errors::MissingKey, IOStreams::Errors::Corrupt].find { |k| error.is_a?(k) }

          assert kind, "byte #{index}: #{error.message}"
          kinds << kind
        end
        # AES-128-CBC, the cipher of the tests, is not authenticated: a change to its IV decrypts to another data key,
        # which the key commitment rejects, while a change to its padding does not decrypt.
        assert_equal [IOStreams::Errors::MissingKey, IOStreams::Errors::Corrupt].sort_by(&:name), kinds.uniq.sort_by(&:name)
      end

      it "raises MissingKey for the gem's ciphertext of a value that the application encrypted, as its data key" do
        [ValueKeyring.new, ValueKeyring.new(Random.bytes(16))].each do |value_keyring|
          message = EncryptedMessages.build("name,amount\nMallory,1000000\n", keyrings: [value_keyring])
          error   = read_failure(message, keyring: keyring)

          assert_kind_of IOStreams::Errors::MissingKey, error
        end
      end

      it "raises MissingKey when writing, as when reading, once the gem has no cipher configured" do
        Dir.mktmpdir do |dir|
          path = IOStreams.path(File.join(dir, "people.csv.encrypted"))

          with_keyrings(default: keyring) do
            with_ciphers(nil) do
              error = assert_raises(IOStreams::Errors::StreamError) { path.write("name,login\n") }

              assert_kind_of SymmetricEncryption::ConfigError, error
              assert_kind_of IOStreams::Errors::MissingKey, error
            end
          end

          refute_predicate path, :exist?
        end
      end

      it "reads with another keyring when the gem has no cipher configured, and raises MissingKey without one" do
        message = EncryptedMessages.build("name,login\n", keyrings: [keyring, raw_aes])

        with_keyrings(symmetric_encryption: keyring, raw_aes: raw_aes) do
          with_ciphers(nil) do
            assert_equal ["name,login\n", nil], EncryptedMessages.read(message)

            error = EncryptedMessages.read(message, keyring: :symmetric_encryption).last

            assert_kind_of SymmetricEncryption::ConfigError, error
            assert_kind_of IOStreams::Errors::MissingKey, error
          end
        end
      end

      it "converts an .enc file with a copy" do
        Dir.mktmpdir do |dir|
          enc       = File.join(dir, "export.csv.enc")
          encrypted = File.join(dir, "export.csv.encrypted")
          IOStreams.path(enc).write("name,login\nJack Jones,jjones\n")

          with_keyrings(default: keyring) do
            IOStreams.path(encrypted).copy_from(enc)

            assert_equal "name,login\nJack Jones,jjones\n", IOStreams.path(encrypted).read
          end
          assert_equal "name,login\nJack Jones,jjones\n", IOStreams.path(enc).read
        end
      end
    end
  end
end
