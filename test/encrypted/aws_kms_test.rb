# frozen_string_literal: true

require_relative "../test_helper"
require_relative "messages"
require "open3"
require "rbconfig"
require "securerandom"

class EncryptedAwsKmsTest < Minitest::Test
  # A stand-in for AWS KMS, behind the stubbed responses of an `Aws::KMS::Client`: it encrypts a data key for a key by
  # remembering it, with the key and the encryption context, under a random ciphertext, and decrypts a ciphertext only
  # for the same key and encryption context, as KMS does.
  class FakeKms
    attr_reader :client

    def initialize(key_arn)
      @key_arn = key_arn
      @wrapped = {}
      @client  = Aws::KMS::Client.new(stub_responses: true)
      @client.stub_responses(:encrypt, ->(request) { encrypt(request.params) })
      @client.stub_responses(:decrypt, ->(request) { decrypt(request.params) })
    end

    private

    def encrypt(params)
      ciphertext           = SecureRandom.random_bytes(48)
      @wrapped[ciphertext] = [params[:plaintext], params[:encryption_context]]
      {key_id: @key_arn, ciphertext_blob: ciphertext}
    end

    def decrypt(params)
      plaintext, context = @wrapped[params[:ciphertext_blob]]
      return "InvalidCiphertextException" unless plaintext && context == params[:encryption_context]

      {key_id: @key_arn, plaintext: plaintext}
    end
  end

  describe IOStreams::Encrypted::Keyrings::AwsKms do
    let(:key_arn) { "arn:aws:kms:us-east-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab" }
    let(:other_arn) { "arn:aws:kms:us-east-1:111122223333:key/0987dcba-09fe-87dc-65ba-ab0987654321" }
    let(:client) { Aws::KMS::Client.new(stub_responses: true) }
    let(:keyring) { IOStreams.keyring(:aws_kms, key_id: key_arn, client: client) }
    let(:data_key) { Random.bytes(32) }
    let(:context) { IOStreams::Encrypted::Context.new("tenant" => "42", "purpose" => "export") }

    before do
      IOStreams::Utils.load_soft_dependency("aws-sdk-kms", "AWS KMS keyrings")
    end

    # Returns [IOStreams::Encrypted::WrappedKey] a data key wrapped with the KMS key of the supplied ARN.
    def kms_key(arn = key_arn, ciphertext: "wrapped data key")
      IOStreams::Encrypted::WrappedKey.new(provider_id: "aws-kms", provider_info: arn, ciphertext: ciphertext)
    end

    # Returns [Array<Array(Symbol, Hash)>] the operation and parameters of each request that the client made.
    def requests
      client.api_requests.map { |request| [request[:operation_name], request[:params]] }
    end

    describe "#wrap" do
      it "asks KMS to encrypt the data key with the key and the encryption context" do
        client.stub_responses(:encrypt, key_id: key_arn, ciphertext_blob: "wrapped data key")
        wrapped = keyring.wrap(data_key, context)

        assert_equal [[:encrypt, {key_id: key_arn, plaintext: data_key, encryption_context: context.to_h}]], requests
        assert_instance_of IOStreams::Encrypted::WrappedKey, wrapped
        assert_equal "aws-kms", wrapped.provider_id
        assert_equal key_arn.b, wrapped.provider_info
        assert_equal "wrapped data key".b, wrapped.ciphertext
      end

      it "records the ARN of the key that KMS answers with, for a key named by an alias" do
        client.stub_responses(:encrypt, key_id: key_arn, ciphertext_blob: "wrapped data key")
        wrapped = IOStreams.keyring(:aws_kms, key_id: "alias/acme-files", client: client).wrap(data_key, context)

        assert_equal "alias/acme-files", requests.first.last[:key_id]
        assert_equal key_arn.b, wrapped.provider_info
      end

      it "supplies the grant tokens" do
        client.stub_responses(:encrypt, key_id: key_arn, ciphertext_blob: "wrapped data key")
        IOStreams.keyring(:aws_kms, key_id: key_arn, client: client, grant_tokens: %w[token-1 token-2]).wrap(data_key, context)

        assert_equal %w[token-1 token-2], requests.first.last[:grant_tokens]
      end

      it "raises MissingKey when KMS answers with a key that is not the ARN of a key" do
        client.stub_responses(:encrypt, key_id: "1234abcd-12ab-34cd-56ef-1234567890ab", ciphertext_blob: "wrapped data key")
        error = assert_raises(IOStreams::Errors::MissingKey) { keyring.wrap(data_key, context) }

        assert_instance_of IOStreams::Errors::StreamFailure, error
        assert_includes error.message, "which is not the ARN of a key"
      end
    end

    describe "#unwrap" do
      it "asks KMS to decrypt the wrapped data key of its key, with the key and the encryption context" do
        client.stub_responses(:decrypt, key_id: key_arn, plaintext: data_key)

        assert_equal data_key, keyring.unwrap([kms_key], context)
        assert_equal [[:decrypt, {key_id: key_arn, ciphertext_blob: "wrapped data key".b, encryption_context: context.to_h}]],
                     requests
      end

      it "supplies the grant tokens" do
        client.stub_responses(:decrypt, key_id: key_arn, plaintext: data_key)
        keyring = IOStreams.keyring(:aws_kms, key_id: key_arn, client: client, grant_tokens: ["token-1"])

        assert_equal data_key, keyring.unwrap([kms_key], context)
        assert_equal ["token-1"], requests.first.last[:grant_tokens]
      end

      it "answers nil for the wrapped data keys of other providers and other keys, without a request" do
        raw_aes = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files", key: IOStreams.generate_key)

        assert_nil keyring.unwrap([raw_aes.wrap(data_key, context), kms_key(other_arn)], context)
        assert_empty requests
      end

      it "answers nil, without a request, when its key is not named by a key ARN, which no wrapped data key names" do
        ["alias/acme-files", "arn:aws:kms:us-east-1:111122223333:alias/acme-files",
         "1234abcd-12ab-34cd-56ef-1234567890ab"].each do |key_id|
          assert_nil IOStreams.keyring(:aws_kms, key_id: key_id, client: client).unwrap([kms_key], context)
        end
        assert_empty requests
      end

      it "unwraps its own wrapped data key among those of other keys" do
        client.stub_responses(:decrypt, key_id: key_arn, plaintext: data_key)

        assert_equal data_key, keyring.unwrap([kms_key(other_arn), kms_key], context)
        assert_equal 1, requests.size
      end

      it "answers nil for a wrapped data key that KMS does not decrypt, trying the next of its own" do
        %w[InvalidCiphertextException IncorrectKeyException].each do |code|
          client.stub_responses(:decrypt, [code, {key_id: key_arn, plaintext: data_key}])

          assert_equal data_key, keyring.unwrap([kms_key(ciphertext: "a"), kms_key(ciphertext: "b")], context)

          client.stub_responses(:decrypt, code)

          assert_nil keyring.unwrap([kms_key], context)
        end
      end

      it "answers nil when KMS answers with another key, or a data key of another length" do
        client.stub_responses(:decrypt, [{key_id: other_arn, plaintext: data_key}, {key_id: key_arn, plaintext: Random.bytes(16)}])

        assert_nil keyring.unwrap([kms_key], context)
        assert_nil keyring.unwrap([kms_key], context)
      end

      it "raises Corrupt for a wrapped data key of KMS whose provider information is not the ARN of a key" do
        ["arn:aws:kms:us-east-1:111122223333:alias/acme-files", "1234abcd", "arn:aws:s3:::bucket", "\xFF".b].each do |info|
          error = assert_raises(IOStreams::Errors::Corrupt) { keyring.unwrap([kms_key(info)], context) }

          assert_instance_of IOStreams::Errors::StreamFailure, error
          assert_includes error.message, "is not the ARN of a key"
        end
        assert_empty requests
      end

      it "cuts long provider information short in the message of Corrupt" do
        error = assert_raises(IOStreams::Errors::Corrupt) { keyring.unwrap([kms_key("x" * 65_000)], context) }

        assert_operator error.message.size, :<, 300
        assert error.message.end_with?("#{('x' * 100).inspect}...")
      end
    end

    describe "failures" do
      it "tags the exception of a key that may not be used, is disabled or does not exist as MissingKey, keeping its class" do
        %w[AccessDeniedException DisabledException NotFoundException KMSInvalidStateException InvalidKeyUsageException
           UnrecognizedClientException].each do |code|
          client.stub_responses(:decrypt, code)
          client.stub_responses(:encrypt, code)

          [-> { keyring.unwrap([kms_key], context) }, -> { keyring.wrap(data_key, context) }].each do |call|
            error = assert_raises(IOStreams::Errors::MissingKey, code) { call.call }

            assert_equal code, error.code
            assert_kind_of Aws::KMS::Errors::ServiceError, error
            refute_kind_of IOStreams::Errors::Unavailable, error
          end
        end
      end

      it "tags missing credentials as MissingKey" do
        client.stub_responses(:decrypt, Aws::Errors::MissingCredentialsError.new("unable to sign request without credentials set"))
        error = assert_raises(IOStreams::Errors::MissingKey) { keyring.unwrap([kms_key], context) }

        assert_instance_of Aws::Errors::MissingCredentialsError, error
      end

      it "tags KMS that could not handle the request at the time as Unavailable, keeping its class" do
        %w[ThrottlingException KMSInternalException DependencyTimeoutException KeyUnavailableException].each do |code|
          client.stub_responses(:decrypt, code)
          client.stub_responses(:encrypt, code)

          [-> { keyring.unwrap([kms_key], context) }, -> { keyring.wrap(data_key, context) }].each do |call|
            error = assert_raises(IOStreams::Errors::Unavailable, code) { call.call }

            assert_equal code, error.code
            refute_kind_of IOStreams::Errors::MissingKey, error
          end
        end
      end

      it "tags a response of a status that means KMS could not handle the request as Unavailable" do
        [429, 500, 502, 503, 504].each do |status|
          client.stub_responses(:decrypt, {status_code: status, headers: {}, body: ""})
          error = assert_raises(IOStreams::Errors::Unavailable, status.to_s) { keyring.unwrap([kms_key], context) }

          assert_equal status, error.context.http_response.status_code
        end
      end

      it "tags KMS that cannot be reached as Unavailable, but not a host that does not resolve" do
        client.stub_responses(:decrypt, Seahorse::Client::NetworkingError.new(Errno::ECONNREFUSED.new))
        error = assert_raises(IOStreams::Errors::Unavailable) { keyring.unwrap([kms_key], context) }

        assert_instance_of Seahorse::Client::NetworkingError, error

        skip_without_resolution_error
        client.stub_responses(:decrypt, Seahorse::Client::NetworkingError.new(resolution_error(Socket::EAI_NONAME)))
        error = assert_raises(IOStreams::Errors::MissingKey) { keyring.unwrap([kms_key], context) }

        assert_instance_of Seahorse::Client::NetworkingError, error
      end
    end

    describe "an .encrypted file" do
      let(:kms) { FakeKms.new(key_arn) }
      let(:kms_keyring) { IOStreams.keyring(:aws_kms, key_id: key_arn, client: kms.client) }
      let(:raw_aes) { IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: IOStreams.generate_key) }
      let(:csv) { "name,login\nJack Jones,jjones\nJill Smith,jsmith\n" }

      def write(**options)
        output = StringIO.new
        IOStreams.stream(output).stream(:encrypted, **options).write(csv)
        output.string
      end

      def read(data, **options)
        IOStreams.stream(StringIO.new(data)).stream(:encrypted, **options).read
      end

      it "writes and reads a file, with one request to KMS each, with its encryption context" do
        data   = write(keyring: kms_keyring, context: {"tenant" => "42"})
        header = EncryptedMessages.header(data)

        assert_equal ["aws-kms"], header.wrapped_keys.map(&:provider_id)
        assert_equal [key_arn.b], header.wrapped_keys.map(&:provider_info)
        assert_equal csv, read(data, keyring: kms_keyring)
        contexts = kms.client.api_requests.map { |request| [request[:operation_name], request[:params][:encryption_context]] }

        assert_equal [[:encrypt, {"tenant" => "42"}], [:decrypt, {"tenant" => "42"}]], contexts
      end

      it "writes and reads a file of a registered keyring" do
        with_keyrings(default: kms_keyring) do
          Dir.mktmpdir("iostreams") do |dir|
            path = IOStreams.path(dir, "people.csv.encrypted")
            path.write(csv)

            assert_equal csv, path.read
            refute_includes File.binread(path.to_s), "jjones"
          end
        end
      end

      it "writes a file that a raw AES keyring alone reads, without a request to KMS, and the KMS keyring alone" do
        with_keyrings(default: kms_keyring, archive: raw_aes) do
          data = write(keyring: %i[default archive])

          assert_equal %w[aws-kms acme], EncryptedMessages.header(data).wrapped_keys.map(&:provider_id)
          assert_equal csv, read(data, keyring: :archive)
          assert_equal([:encrypt], kms.client.api_requests.map { |request| request[:operation_name] })
          assert_equal csv, read(data, keyring: :default)
        end
      end

      it "reads a file with another keyring when KMS could not handle the request, or refused it" do
        with_keyrings(default: kms_keyring, archive: raw_aes) do
          data = write(keyring: %i[default archive])

          %w[ThrottlingException AccessDeniedException].each do |code|
            kms.client.stub_responses(:decrypt, code)

            assert_equal csv, read(data)
          end
        end
      end

      it "raises MissingKey, naming the KMS key, when no keyring unwraps its data key" do
        data  = write(keyring: kms_keyring)
        error = assert_raises(IOStreams::Errors::MissingKey) { read(data, keyring: raw_aes) }

        assert_includes error.message, "wrapped with the AWS KMS key #{key_arn.inspect}: register a keyring of that key"
      end

      it "raises MissingKey for a file of another encryption context, which KMS does not decrypt" do
        data = write(keyring: kms_keyring, context: {"tenant" => "tenant-0042"})
        data = data.sub("tenant-0042", "tenant-0043")

        assert_raises(IOStreams::Errors::MissingKey) { read(data, keyring: kms_keyring) }
      end

      it "raises Unavailable when KMS could not handle the request, keeping the exception of the AWS SDK" do
        data = write(keyring: kms_keyring)
        kms.client.stub_responses(:decrypt, "ThrottlingException")
        error = assert_raises(IOStreams::Errors::Unavailable) { read(data, keyring: kms_keyring) }

        assert_instance_of Aws::KMS::Errors::ThrottlingException, error
      end
    end

    describe ".new" do
      it "takes the ARN of a key or of an alias, the ID of a key, or the name of an alias" do
        [key_arn, "arn:aws-cn:kms:cn-north-1:111122223333:alias/acme-files", "alias/acme-files",
         "1234abcd-12ab-34cd-56ef-1234567890ab", "mrk-1234abcd12ab34cd56ef1234567890ab"].each do |key_id|
          assert_equal key_id, IOStreams.keyring(:aws_kms, key_id: key_id, client: client).key_id
        end
      end

      it "raises for a key identifier that is not one of a KMS key" do
        [nil, :key, "", "alias/", "arn:aws:kms:us-east-1:111122223333:key/", "arn:aws:kms:us-east-1:111122223333:secret/a",
         "arn:aws:s3:us-east-1:111122223333:key/a", "arn:aws:kms::111122223333:key/a", "arn:aws:kms:us-east-1:key/a",
         "my key", "\xFF".b, "a" * 2049].each do |key_id|
          error = assert_raises(ArgumentError, key_id.inspect) { IOStreams.keyring(:aws_kms, key_id: key_id, client: client) }

          assert_match(/\AThe key_id of an AWS KMS keyring must be the ARN of a KMS key/, error.message)
        end
      end

      it "raises for a client that is not an Aws::KMS::Client" do
        error = assert_raises(ArgumentError) { IOStreams.keyring(:aws_kms, key_id: key_arn, client: {region: "us-east-1"}) }

        assert_equal "The client of an AWS KMS keyring must be an Aws::KMS::Client, not a Hash", error.message
      end

      it "raises for grant tokens that are not an Array of up to 10 Strings" do
        [["a", 1], [""], "token", Array.new(11) { |i| "token-#{i}" }].each do |grant_tokens|
          assert_raises(ArgumentError, grant_tokens.inspect) do
            IOStreams.keyring(:aws_kms, key_id: key_arn, client: client, grant_tokens: grant_tokens)
          end
        end
      end

      it "raises for a missing or unknown argument" do
        assert_raises(ArgumentError) { IOStreams.keyring(:aws_kms, client: client) }
        assert_raises(ArgumentError) { IOStreams.keyring(:aws_kms, key_id: key_arn, client: client, region: "us-east-1") }
      end

      it "makes the requests of a key ARN in its region without a client" do
        regions = []
        Aws.config[:kms] = {
          stub_responses: {encrypt: lambda { |request|
            regions << request.config.region
            {key_id: "arn:aws:kms:#{request.config.region}:111122223333:key/a", ciphertext_blob: "wrapped data key"}
          }}
        }
        ["arn:aws:kms:eu-west-2:111122223333:key/a", "arn:aws:kms:ap-southeast-1:111122223333:alias/acme-files"].each do |key_id|
          IOStreams.keyring(:aws_kms, key_id: key_id).wrap(data_key, context)
        end

        assert_equal %w[eu-west-2 ap-southeast-1], regions
      ensure
        Aws.config.delete(:kms)
      end

      it "raises LoadError when the aws-sdk-kms gem is not installed" do
        load_error = ->(*) { raise(LoadError, "Please install the gem 'aws-sdk-kms' to support AWS KMS keyrings.") }
        IOStreams::Utils.stub(:load_soft_dependency, load_error) do
          error = assert_raises(LoadError) { IOStreams.keyring(:aws_kms, key_id: key_arn, client: client) }

          assert_includes error.message, "aws-sdk-kms"
        end
      end
    end

    describe "#inspect" do
      it "shows the key identifier, never the client or its credentials" do
        client  = Aws::KMS::Client.new(stub_responses: true, credentials: Aws::Credentials.new("AKIDEXAMPLE", "SECRETEXAMPLE"))
        keyring = IOStreams.keyring(:aws_kms, key_id: key_arn, client: client, grant_tokens: ["token-1"])

        assert_equal "#<IOStreams::Encrypted::Keyrings::AwsKms key_id=#{key_arn.inspect}>", keyring.inspect
        assert_equal keyring.inspect, keyring.to_s

        path = IOStreams.path("people.csv.encrypted").option(:encrypted, keyring: keyring)

        %w[AKIDEXAMPLE SECRETEXAMPLE token-1].each do |secret|
          refute_includes keyring.inspect, secret
          refute_includes path.inspect, secret
        end
      end
    end

    it "is frozen" do
      assert_predicate keyring, :frozen?
    end

    describe ".identity" do
      it "names the ARN of the key of a wrapped data key of KMS" do
        assert_equal "the AWS KMS key #{key_arn.inspect}", IOStreams::Encrypted::Keyrings::AwsKms.identity(kms_key)
        assert_equal "the AWS KMS key #{key_arn.inspect}", IOStreams::Encrypted::Keyrings.identity(kms_key)
      end

      it "cuts a long ARN short, since anyone who writes a file chooses it" do
        arn = "arn:aws:kms:us-east-1:111122223333:key/#{'a' * 65_000}"

        assert_equal "the AWS KMS key #{arn[0, 100].inspect}...", IOStreams::Encrypted::Keyrings::AwsKms.identity(kms_key(arn))
      end

      it "answers nil for another wrapped data key, or one of KMS whose provider information is not a key ARN" do
        raw_aes = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files", key: IOStreams.generate_key)

        assert_nil IOStreams::Encrypted::Keyrings::AwsKms.identity(raw_aes.wrap(data_key, context))
        assert_nil IOStreams::Encrypted::Keyrings::AwsKms.identity(kms_key("alias/acme-files"))
      end

      it "does not load the aws-sdk-kms gem" do
        script = <<~RUBY
          require "iostreams"
          wrapped_key = IOStreams::Encrypted::WrappedKey.new(provider_id: "aws-kms", provider_info: #{key_arn.inspect}, ciphertext: "")
          print IOStreams::Encrypted::Keyrings.identity(wrapped_key)
          print defined?(::Aws::KMS) ? " loaded" : " not loaded"
        RUBY
        output, = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)

        assert_equal "the AWS KMS key #{key_arn.inspect} not loaded", output
      end
    end

    # Runs only with the ARN of a real KMS key in KMS_KEY_ARN, and AWS credentials that may encrypt and decrypt with
    # it, which the AWS SDK finds in its environment.
    describe "with AWS KMS" do
      before do
        skip "Supply KMS_KEY_ARN to test with AWS KMS" unless ENV["KMS_KEY_ARN"]
      end

      it "writes and reads a file, which only the same encryption context reads" do
        keyring = IOStreams.keyring(:aws_kms, key_id: ENV.fetch("KMS_KEY_ARN"))
        output  = StringIO.new
        IOStreams.stream(output).stream(:encrypted, keyring: keyring, context: {"test" => "iostreams"}).write("id\n1\n")
        data = output.string

        assert_equal [ENV.fetch("KMS_KEY_ARN").b], EncryptedMessages.header(data).wrapped_keys.map(&:provider_info)
        assert_equal "id\n1\n", IOStreams.stream(StringIO.new(data)).stream(:encrypted, keyring: keyring).read
        changed = StringIO.new(data.sub("iostreams", "iostreamz"))
        assert_raises(IOStreams::Errors::MissingKey) { IOStreams.stream(changed).stream(:encrypted, keyring: keyring).read }
      end
    end
  end
end
