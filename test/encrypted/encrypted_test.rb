# frozen_string_literal: true

require_relative "../test_helper"

class EncryptedTest < Minitest::Test
  describe IOStreams::Encrypted do
    describe ".quote" do
      it "quotes text of up to 100 characters as it is" do
        assert_equal "\"tenant\"", IOStreams::Encrypted.quote("tenant")
        assert_equal ("é" * 100).inspect, IOStreams::Encrypted.quote("é" * 100)
        assert_equal "\"\"", IOStreams::Encrypted.quote("")
      end

      it "cuts longer text short at 100 characters" do
        assert_equal "#{('é' * 100).inspect}...", IOStreams::Encrypted.quote("é" * 101)
        assert_equal "#{('a' * 100).inspect}...", IOStreams::Encrypted.quote("a" * 65_535)
      end

      it "escapes what it quotes, as #inspect does" do
        assert_equal "\"a\\nb\\e\"", IOStreams::Encrypted.quote("a\nb\e")
      end
    end
  end
end
