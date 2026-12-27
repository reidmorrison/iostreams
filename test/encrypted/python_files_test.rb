# frozen_string_literal: true

require_relative "../test_helper"

# `.encrypted` files that Python's aws-encryption-sdk 4.0.7 wrote, with a raw master key provider of the raw AES key
# below, namespace "iostreams-test" and key name "python-2026-12", and the encryption context
# {"purpose" => "iostreams test"}, so that each run of the tests reads another implementation's files:
# - empty.txt.encrypted: no plaintext, in frames of 4096 bytes.
# - text.txt.encrypted: text.txt, in frames of 4096 bytes, so in its final frame alone.
# - test.csv.encrypted: test.csv, 138 bytes, in frames of 128 bytes, the shortest that Python writes.
# - text_signed.txt.encrypted: text.txt in the signed suite 0x0578, the SDK's default, in frames of 4096 bytes.
# `rake encrypted_interop` checks more sizes, and both directions.
class EncryptedPythonFilesTest < Minitest::Test
  describe "an .encrypted file that Python's AWS Encryption SDK wrote" do
    let(:keyring) do
      IOStreams.keyring(:raw_aes, namespace: "iostreams-test", name: "python-2026-12",
                                  key: "Bz6Te2gse4P3CAwJ7NjdaJoTUouMAn878uYYFS3qgkc=")
    end

    def path(name)
      IOStreams.path(__dir__, "..", "files", name).option(:encrypted, keyring: keyring)
    end

    def read(name, **options)
      path(name).option(:encrypted, keyring: keyring, **options).reader { |io| io.read.b }
    end

    it "reads one that holds no plaintext" do
      assert_equal "".b, read("empty.txt.encrypted")
    end

    it "reads one in its final frame alone" do
      assert_equal File.binread(File.join(__dir__, "..", "files", "text.txt")), read("text.txt.encrypted")
    end

    it "reads the rows of one in two frames" do
      rows     = []
      expected = []
      path("test.csv.encrypted").each(:hash) { |row| rows << row }
      IOStreams.path(__dir__, "..", "files", "test.csv").each(:hash) { |row| expected << row }

      assert_equal 3, rows.size
      assert_equal expected, rows
    end

    it "reads one that holds the encryption context that reading requires" do
      assert_equal File.binread(File.join(__dir__, "..", "files", "text.txt")),
                   read("text.txt.encrypted", context: {"purpose" => "iostreams test"})
      error = assert_raises(IOStreams::Errors::Corrupt) { read("text.txt.encrypted", context: {"purpose" => "audit"}) }
      assert_includes error.message, "holds \"purpose\" => \"iostreams test\", where reading requires \"purpose\" => \"audit\""
    end

    it "raises MissingKey without the raw AES key, naming it" do
      error = assert_raises(IOStreams::Errors::StreamFailure) do
        IOStreams.path(__dir__, "..", "files", "text.txt.encrypted").option(:encrypted, keyring: TEST_KEYRING).read
      end
      assert_kind_of IOStreams::Errors::MissingKey, error
      assert_includes error.message, "the raw AES key \"python-2026-12\" of namespace \"iostreams-test\""
    end

    it "reads one in the signed suite 0x0578, verifying its signature" do
      assert_equal File.binread(File.join(__dir__, "..", "files", "text.txt")),
                   read("text_signed.txt.encrypted", context: {"purpose" => "iostreams test"})
    end

    it "raises Corrupt for one in the signed suite 0x0578 whose signature was changed, before its plaintext" do
      message = File.binread(File.join(__dir__, "..", "files", "text_signed.txt.encrypted"))
      message.setbyte(message.bytesize - 5, message.getbyte(message.bytesize - 5) ^ 1)
      handed_on = String.new(encoding: Encoding::BINARY)
      error     = assert_raises(IOStreams::Errors::Corrupt) do
        IOStreams.stream(StringIO.new(message)).stream(:encrypted, keyring: keyring).reader do |io|
          while (data = io.read(10))
            handed_on << data
          end
        end
      end

      assert_includes error.message, "the signature in its footer does not verify"
      assert_equal "".b, handed_on
    end
  end
end
