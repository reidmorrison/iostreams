# frozen_string_literal: true

require_relative "../test_helper"
require_relative "aws_vector"

class EncryptedSuiteTest < Minitest::Test
  describe IOStreams::Encrypted::Suite do
    let(:suite) { IOStreams::Encrypted::Suite::COMMIT_KEY }
    let(:data_key) { Random.bytes(32) }
    let(:message_id) { Random.bytes(32) }

    # Returns [String] 32 bytes of HKDF-SHA512, built from HMAC-SHA512 as RFC 5869 describes it, rather than with
    # OpenSSL::KDF.hkdf, which the suite uses: the extract step's key is the HMAC of the input keying material with the
    # salt as its key, and 32 bytes, fewer than one HMAC-SHA512, are the start of the HMAC of the info and the byte 1.
    def hkdf_sha512(ikm, salt, info)
      prk = OpenSSL::HMAC.digest("SHA512", salt, ikm)
      OpenSSL::HMAC.digest("SHA512", prk, "#{info}\x01".b).byteslice(0, 32)
    end

    describe "#derive" do
      it "derives the frame key and the commitment of a message of AWS's test vectors" do
        keys = suite.derive(AwsVector::DATA_KEY, AwsVector::MESSAGE_ID)

        assert_equal AwsVector::FRAME_KEY.unpack1("H*"), keys.frame_key.unpack1("H*")
        assert_equal AwsVector::COMMITMENT.unpack1("H*"), keys.commitment.unpack1("H*")
      end

      it "derives the frame key with HKDF-SHA512 from the data key, salted with the message ID, with the suite ID and DERIVEKEY as info" do
        keys = suite.derive(data_key, message_id)

        assert_equal hkdf_sha512(data_key, message_id, "\x04\x78DERIVEKEY".b), keys.frame_key
      end

      it "derives the commitment with HKDF-SHA512 from the data key, salted with the message ID, with COMMITKEY as info" do
        keys = suite.derive(data_key, message_id)

        assert_equal hkdf_sha512(data_key, message_id, "COMMITKEY"), keys.commitment
      end

      it "derives another frame key, but the same commitment, for the signed suite, whose ID is in the info" do
        keys   = suite.derive(data_key, message_id)
        signed = IOStreams::Encrypted::Suite::COMMIT_KEY_ECDSA_P384.derive(data_key, message_id)

        assert_equal hkdf_sha512(data_key, message_id, "\x05\x78DERIVEKEY".b), signed.frame_key
        refute_equal keys.frame_key, signed.frame_key
        assert_equal keys.commitment, signed.commitment
      end

      it "derives other keys for another message ID" do
        keys  = suite.derive(data_key, message_id)
        other = suite.derive(data_key, Random.bytes(32))

        refute_equal keys.frame_key, other.frame_key
        refute_equal keys.commitment, other.commitment
      end

      it "raises ArgumentError for a data key that is not 32 bytes" do
        error = assert_raises(ArgumentError) { suite.derive(Random.bytes(16), message_id) }

        assert_equal "A data key must be a String of 32 bytes", error.message
        assert_raises(ArgumentError) { suite.derive(nil, message_id) }
      end

      it "raises ArgumentError for a message ID that is not 32 bytes" do
        error = assert_raises(ArgumentError) { suite.derive(data_key, Random.bytes(16)) }

        assert_equal "A message ID must be a String of 32 bytes", error.message
      end

      it "does not show the frame key in what it returns, also with pp" do
        require "pp"
        keys  = suite.derive(AwsVector::DATA_KEY, AwsVector::MESSAGE_ID)
        shown = AwsVector::FRAME_KEY.inspect[1..-2]

        [keys.inspect, keys.to_s, keys.pretty_inspect].each do |text|
          refute_includes text, shown
          refute_includes text, AwsVector::FRAME_KEY.unpack1("H*")
          assert_includes text, "frame_key=[FILTERED]"
        end
        refute_respond_to keys, :to_h
        assert_predicate keys, :frozen?
      end
    end

    describe ".find" do
      it "returns the suite of each ID of version 2" do
        assert_equal IOStreams::Encrypted::Suite::COMMIT_KEY, IOStreams::Encrypted::Suite.find(0x0478)
        assert_equal IOStreams::Encrypted::Suite::COMMIT_KEY_ECDSA_P384, IOStreams::Encrypted::Suite.find(0x0578)
      end

      it "returns nil for a suite of version 1, or an unknown ID" do
        assert_nil IOStreams::Encrypted::Suite.find(0x0178)
        assert_nil IOStreams::Encrypted::Suite.find(0x0479)
      end
    end

    it "names each suite as the AWS Encryption SDKs and CLI do" do
      assert_equal "0x0478 (AES_256_GCM_HKDF_SHA512_COMMIT_KEY)", IOStreams::Encrypted::Suite::COMMIT_KEY.to_s
      assert_equal "0x0578 (AES_256_GCM_HKDF_SHA512_COMMIT_KEY_ECDSA_P384)",
                   IOStreams::Encrypted::Suite::COMMIT_KEY_ECDSA_P384.to_s
    end

    it "knows which suite signs" do
      refute_predicate IOStreams::Encrypted::Suite::COMMIT_KEY, :signed?
      assert_predicate IOStreams::Encrypted::Suite::COMMIT_KEY_ECDSA_P384, :signed?
    end
  end
end
