# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../s3_stub"
require_relative "messages"
require "json"

# `.encrypted` files through a path, as an application reads and writes them, whatever the store.
class EncryptedPathTest < Minitest::Test
  describe "an .encrypted path" do
    let(:records) do
      [
        {"name" => "Jack Jones", "login" => "jjones"},
        {"name" => "Jill Smith", "login" => "jsmith"}
      ]
    end
    let(:dir) { Dir.mktmpdir("iostreams") }
    let(:archive) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "archive-2026", key: IOStreams.generate_key) }

    after do
      FileUtils.rm_rf(dir)
    end

    # Writes the records to the path, and returns what reading it back returns.
    def round_trip(path)
      path.writer(:hash) do |writer|
        records.each { |record| writer << record }
      end
      rows(path)
    end

    # The records that reading the path returns.
    def rows(path)
      rows = []
      path.each(:hash) { |row| rows << row }
      rows
    end

    describe "on a local file" do
      it "writes and reads the records of a .csv.encrypted file" do
        path = IOStreams.path(dir, "people.csv.encrypted")

        assert_equal records, round_trip(path)
        assert_equal({encrypted: {}}, path.pipeline)
        assert_equal "name,login\nJack Jones,jjones\nJill Smith,jsmith\n", path.read
        refute_includes File.binread(path.to_s), "jjones"
      end

      it "writes and reads the records of a .csv.gz.encrypted file, compressed before it is encrypted" do
        path = IOStreams.path(dir, "people.csv.gz.encrypted")

        assert_equal records, round_trip(path)
        assert_equal({gz: {}, encrypted: {}}, path.pipeline)
        # The plaintext of the frames is gzip.
        assert_equal "\x1F\x8B".b, IOStreams.path(dir, "people.csv.gz.encrypted").stream(:encrypted).read.b.byteslice(0, 2)
      end

      it "is encrypted, and not compressed" do
        assert_predicate IOStreams.path("people.csv.encrypted"), :encrypted?
        refute_predicate IOStreams.path("people.csv.encrypted"), :compressed?
        assert_predicate IOStreams.path("people.csv.gz.encrypted"), :compressed?
      end

      it "writes with the keyrings that the path names, each of which alone reads the file" do
        with_keyrings(default: TEST_KEYRING, archive: archive) do
          path = IOStreams.path(dir, "people.csv.encrypted").option(:encrypted, keyring: %i[default archive],
                                                                                context: {"tenant" => "42"})
          path.writer(:hash) { |writer| records.each { |record| writer << record } }

          %i[default archive].each do |name|
            assert_equal records, rows(IOStreams.path(dir, "people.csv.encrypted").option(:encrypted, keyring: name))
          end
          assert_equal records, rows(path)
        end
      end

      it "copies a file to .encrypted, encrypting it, and back" do
        source = IOStreams.path(dir, "people.csv")
        source.write("name,login\nJack Jones,jjones\n")
        IOStreams.path(dir, "people.csv.encrypted").copy_from(source)
        IOStreams.path(dir, "copy.csv").copy_from(IOStreams.path(dir, "people.csv.encrypted"))

        assert_equal "name,login\nJack Jones,jjones\n", IOStreams.path(dir, "copy.csv").read
      end
    end

    describe "on S3" do
      before do
        IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
        S3Stub.install unless ENV["S3_BUCKET_NAME"]
      end

      after do
        S3Stub.uninstall unless ENV["S3_BUCKET_NAME"]
      end

      let(:root) { "s3://#{ENV.fetch('S3_BUCKET_NAME', 'iostreams-test')}/iostreams_test" }

      it "writes and reads the records of a .csv.encrypted and a .csv.gz.encrypted file" do
        %w[people.csv.encrypted people.csv.gz.encrypted].each do |name|
          path = IOStreams.path(root, name)

          assert_equal records, round_trip(path)
          refute_includes IOStreams.path(root, name).raw.read, "jjones"
        ensure
          path&.delete
        end
      end
    end

    describe "#to_h" do
      def restored(path)
        IOStreams.path(JSON.parse(JSON.generate(path.to_h)))
      end

      it "holds the name of a keyring as its text, which creates the same path again" do
        path = IOStreams.path(dir, "people.csv.encrypted").option(:encrypted, keyring: :archive, context: {"tenant" => "42"})

        assert_equal({"keyring" => "archive", "context" => {"tenant" => "42"}}, path.to_h.dig("streams", "options", "encrypted"))
        with_keyrings(default: TEST_KEYRING, archive: archive) do
          restored(path).writer(:hash) { |writer| records.each { |record| writer << record } }

          assert_equal ["acme"], EncryptedMessages.header(File.binread(path.to_s)).wrapped_keys.map(&:provider_id)
          assert_equal records, rows(restored(path))
        end
      end

      it "holds an Array of names of keyrings as their text" do
        path = IOStreams.path("people.csv.encrypted").option(:encrypted, keyring: [:default, "archive"])

        assert_equal({"keyring" => %w[default archive]}, path.to_h.dig("streams", "options", "encrypted"))
        assert_equal({encrypted: {keyring: %w[default archive]}}, restored(path).pipeline)
      end

      it "raises for a keyring itself, which the program holds, never showing its key" do
        keyring = IOStreams.keyring(:raw_aes, namespace: "acme", name: "a", key: IOStreams.generate_key)
        path    = IOStreams.path("people.csv.encrypted").option(:encrypted, keyring: keyring)
        error   = assert_raises(ArgumentError) { path.to_h }

        assert_equal "The :encrypted stream cannot be stored, since its keyring option holds a " \
                     "IOStreams::Encrypted::Keyrings::RawAes, which JSON does not hold as it is: supply a String, a " \
                     "number, true, false, nil, or an Array or Hash of them", error.message
        assert_raises(ArgumentError) { path.to_h(secrets: true) }
      end
    end
  end
end
