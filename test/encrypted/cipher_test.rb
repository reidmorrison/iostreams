# frozen_string_literal: true

require_relative "../test_helper"

class EncryptedCipherTest < Minitest::Test
  # Test cases 13, 14 and 16 of AES-256 of "The Galois/Counter Mode of Operation (GCM)" by McGrew and Viega, which NIST
  # published with SP 800-38D: no plaintext with a key and an IV of zeros, as the tag of a header has, one block of
  # zeros, and a plaintext of 60 bytes with associated data.
  KNOWN_ANSWERS = [
    {
      key: "0" * 64, iv: "0" * 24, aad: "", plaintext: "", ciphertext: "", tag: "530f8afbc74536b9a963b4f1c4cb738b"
    },
    {
      key: "0" * 64, iv: "0" * 24, aad: "", plaintext: "0" * 32, ciphertext: "cea7403d4d606b6e074ec5d3baf39d18",
      tag: "d0d1c8a799996bf0265b98b5d48ab919"
    },
    {
      key:        "feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308",
      iv:         "cafebabefacedbaddecaf888",
      aad:        "feedfacedeadbeeffeedfacedeadbeefabaddad2",
      plaintext:  "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0" \
                  "de657ba637b39",
      ciphertext: "522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa8cb08e48590dbb3da7b08b1056828838c5f61e6393b" \
                  "a7a0abcc9f662",
      tag:        "76fc6ece0f4e1768cddf8853bb2d551b"
    }
  ].map { |vector| vector.transform_values { |hex| [hex].pack("H*") } }.freeze

  describe IOStreams::Encrypted::Cipher do
    let(:key) { KNOWN_ANSWERS.last[:key] }
    let(:iv) { KNOWN_ANSWERS.last[:iv] }
    let(:aad) { KNOWN_ANSWERS.last[:aad] }
    let(:plaintext) { KNOWN_ANSWERS.last[:plaintext] }
    let(:sealed) { KNOWN_ANSWERS.last[:ciphertext] + KNOWN_ANSWERS.last[:tag] }

    def open_with(key: self.key, iv: self.iv, aad: self.aad, sealed: self.sealed)
      IOStreams::Encrypted::Cipher.open(key: key, iv: iv, aad: aad, sealed: sealed)
    end

    def assert_corrupt(&)
      error = assert_raises(IOStreams::Errors::Corrupt, &)

      assert_instance_of IOStreams::Errors::StreamFailure, error
      assert_equal "The encrypted data was changed or damaged: its authentication tag does not verify", error.message
    end

    # Returns [String] the bytes with the bit of the supplied byte flipped.
    def flip(bytes, index)
      flipped = bytes.dup
      flipped.setbyte(index, flipped.getbyte(index) ^ 1)
      flipped
    end

    it "uses the JDK's AES-GCM on JRuby, and OpenSSL's otherwise" do
      expected = defined?(JRuby) ? IOStreams::Encrypted::Cipher::Jdk : IOStreams::Encrypted::Cipher::Openssl

      assert_equal expected, IOStreams::Encrypted::Cipher::LIBRARY
    end

    describe ".seal" do
      it "returns the ciphertext followed by the tag of each known answer" do
        KNOWN_ANSWERS.each do |vector|
          sealed = IOStreams::Encrypted::Cipher.seal(key: vector[:key], iv: vector[:iv], aad: vector[:aad], plaintext: vector[:plaintext])

          assert_equal (vector[:ciphertext] + vector[:tag]).unpack1("H*"), sealed.unpack1("H*")
          assert_equal Encoding::BINARY, sealed.encoding
        end
      end

      it "seals twice with the same key and IV, using a new cipher each time" do
        first  = IOStreams::Encrypted::Cipher.seal(key: key, iv: iv, aad: aad, plaintext: plaintext)
        second = IOStreams::Encrypted::Cipher.seal(key: key, iv: iv, aad: aad, plaintext: plaintext)

        assert_equal sealed, first
        assert_equal sealed, second
      end

      it "seals an empty plaintext with associated data and an IV of zeros, as the tag of a header" do
        zeros  = "\0".b * IOStreams::Encrypted::Cipher::IV_LENGTH
        header = IOStreams::Encrypted::Cipher.seal(key: key, iv: zeros, aad: "a header", plaintext: "")

        assert_equal IOStreams::Encrypted::Cipher::TAG_LENGTH, header.bytesize
        assert_equal "", open_with(iv: zeros, aad: "a header", sealed: header)
      end

      it "seals more than a frame of data" do
        data   = Random.bytes(65_537)
        sealed = IOStreams::Encrypted::Cipher.seal(key: key, iv: iv, aad: aad, plaintext: data)

        assert_equal data.bytesize + IOStreams::Encrypted::Cipher::TAG_LENGTH, sealed.bytesize
        assert_equal data, open_with(sealed: sealed)
      end

      it "raises ArgumentError for a key that is not 32 bytes, which the JDK would take as AES-128" do
        error = assert_raises(ArgumentError) do
          IOStreams::Encrypted::Cipher.seal(key: key.byteslice(0, 16), iv: iv, aad: aad, plaintext: plaintext)
        end

        assert_equal "An AES-256 key must be a String of 32 bytes", error.message
      end

      it "raises ArgumentError for an IV that is not 12 bytes" do
        error = assert_raises(ArgumentError) do
          IOStreams::Encrypted::Cipher.seal(key: key, iv: "#{iv}1234", aad: aad, plaintext: plaintext)
        end

        assert_equal "An IV must be a String of 12 bytes", error.message
      end

      it "raises ArgumentError for associated data or a plaintext that is not a String" do
        error = assert_raises(ArgumentError) { IOStreams::Encrypted::Cipher.seal(key: key, iv: iv, aad: nil, plaintext: plaintext) }

        assert_equal "The associated data must be a String, not NilClass", error.message

        error = assert_raises(ArgumentError) { IOStreams::Encrypted::Cipher.seal(key: key, iv: iv, aad: aad, plaintext: 12) }

        assert_equal "The data must be a String, not Integer", error.message
      end
    end

    describe ".open" do
      it "returns the plaintext of each known answer" do
        KNOWN_ANSWERS.each do |vector|
          opened = open_with(key: vector[:key], iv: vector[:iv], aad: vector[:aad], sealed: vector[:ciphertext] + vector[:tag])

          assert_equal vector[:plaintext].unpack1("H*"), opened.unpack1("H*")
          assert_equal Encoding::BINARY, opened.encoding
        end
      end

      it "raises Corrupt for a changed byte of the ciphertext" do
        assert_corrupt { open_with(sealed: flip(sealed, 0)) }
        assert_corrupt { open_with(sealed: flip(sealed, plaintext.bytesize - 1)) }
      end

      it "raises Corrupt for a changed byte of the tag" do
        assert_corrupt { open_with(sealed: flip(sealed, sealed.bytesize - 1)) }
      end

      it "raises Corrupt for another IV" do
        assert_corrupt { open_with(iv: flip(iv, 11)) }
      end

      it "raises Corrupt for other associated data" do
        assert_corrupt { open_with(aad: flip(aad, 0)) }
        assert_corrupt { open_with(aad: "") }
      end

      it "raises Corrupt for another key" do
        assert_corrupt { open_with(key: flip(key, 31)) }
      end

      it "raises Corrupt for a tag that is cut short, rather than checking fewer bytes of it" do
        assert_corrupt { open_with(sealed: sealed.byteslice(0, sealed.bytesize - 1)) }
        assert_corrupt { open_with(sealed: KNOWN_ANSWERS.last[:tag].byteslice(0, 15)) }
        assert_corrupt { open_with(sealed: "") }
      end

      it "raises Corrupt for a tag that does not verify an empty plaintext" do
        zeros = "\0".b * IOStreams::Encrypted::Cipher::IV_LENGTH
        tag   = IOStreams::Encrypted::Cipher.seal(key: key, iv: zeros, aad: "a header", plaintext: "")

        assert_corrupt { open_with(iv: zeros, aad: "another header", sealed: tag) }
      end

      it "raises ArgumentError for a key that is not 32 bytes" do
        assert_raises(ArgumentError) { open_with(key: "#{key}1") }
      end
    end
  end
end
