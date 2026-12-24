# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "net/http"
require "stringio"
require "zip"

# Checks `.encrypted` against AWS's decrypt test vectors of the AWS Encryption SDK, the set that its Python SDK 2.3.0
# wrote: https://github.com/awslabs/aws-encryption-sdk-test-vectors, by Amazon.com, Inc. or its affiliates, under the
# Apache License 2.0, downloaded at the commit that it pins, and not copied into IOStreams. The set holds 9,089
# messages, each with the keys that decrypt it and what decrypting it must return: its plaintext, or an error, for a
# message that was changed or cut short on purpose. Too slow and too large for the standard tests, so it runs on demand:
#
#   bundle exec rake encrypted_vectors
#
# It checks the header of each message, then decrypts it whole, as an application reads a `.encrypted` file:
# - The header of each message in version 2 of the message format is read, written back byte for byte, and its
#   encryption context serialized to the same bytes again, or it raises `IOStreams::Errors::Corrupt`, which only a
#   message that must not decrypt, or one whose content is not framed, which IOStreams does not read, may do.
# - A message in version 1 of the message format, or that is not one at all, raises `IOStreams::Errors::Corrupt`.
# - For each message of suite 0x0478, and of the signed suite 0x0578, with framed content whose data key a 256-bit raw
#   AES key wraps, the raw AES keyring of that key unwraps its data key, and the commitment and the tag of the header
#   verify with it, while another data key raises `IOStreams::Errors::Corrupt`.
# - Each message is then decrypted whole with the raw AES keyring of the 256-bit key, and SmallKeys, a keyring of the
#   raw AES keys of 128 and 192 bits that only this check has, since IOStreams' takes only 256-bit keys: the 16
#   messages of each suite whose data key the 256-bit key wraps decrypt to their plaintext, verifying the signature
#   of those of the signed suite, and raise `IOStreams::Errors::MissingKey` for a keyring of the same name with other
#   key material, and so do those whose data key a key of 128 or 192 bits wraps. Every message not framed or of
#   version 1 raises `IOStreams::Errors::Corrupt`, and every message that must not decrypt raises
#   `IOStreams::Errors::Corrupt`, or `IOStreams::Errors::MissingKey` when no keyring here unwraps its data key, such as
#   one whose wrapped data key or encryption context was changed: most of them are the 4,212 copies of a signed message,
#   with a 128-bit key, each with one bit flipped or cut short at one byte, and those whose signature or footer was
#   changed raise for the signature. The messages whose data key only an AWS KMS key or an RSA key unwraps are skipped,
#   and counted by their key, as are the 2 that must raise only in a mode that reads only unsigned messages, which
#   IOStreams does not have.
module EncryptedVectors
  # The commit of https://github.com/awslabs/aws-encryption-sdk-test-vectors whose vectors are read.
  COMMIT = "b6a6c91e62cc67f891b5dc3d11b0f047d10baf76"

  # The archive of the vectors within the repository.
  ARCHIVE = "vectors/awses-decrypt/python-2.3.0.zip"

  # The SHA-256 digest of the archive at the commit.
  SHA256 = "99b01e3bd61dfec2fc945392a0e374f510d055229fe6bb8d14ef993527164b05"

  # Where the vectors are downloaded to, once for each commit.
  ROOT = File.expand_path("../tmp/encrypted_vectors", __dir__)

  # The number of messages of each suite, 0x0478 and the signed 0x0578, whose data key a 256-bit raw AES key wraps,
  # and whose content is framed: 4 more of each suite and key are not framed.
  RAW_AES_256_COUNT = 16

  # The namespace of the raw AES keys of the vectors, as their provider ID, spelled as the vectors spell it.
  NAMESPACE = "aws-raw-vectors-persistant"

  # The first 3 bytes of a message of version 2 in the signed suite 0x0578.
  SIGNED = "\x02\x05\x78".b.freeze

  # The keys of the vectors of 128 and 192 bits, which SmallKeys unwraps with.
  SMALL_KEYS = %w[aes-128 aes-192].freeze

  # A keyring of raw AES keys of 128 and 192 bits, which this check has so that it decrypts the messages whose data
  # key only such a key wraps, while IOStreams' raw AES keyring takes only 256-bit keys. It unwraps as a raw AES keyring
  # does, see `IOStreams::Encrypted::Keyrings::RawAes`, with OpenSSL's AES-GCM of the key's size, and never wraps.
  class SmallKeys
    # The length of the tag in bits, and of the IV in bytes, as the provider information holds them.
    TAG_AND_IV_LENGTHS = [128, 12].pack("NN").freeze

    # Parameters
    #   keys: [Hash<String, String>]
    #     The bytes of each key, by its name.
    def initialize(keys)
      @keys = keys
    end

    def wrap(_data_key, _context)
      raise(NotImplementedError, "The keys of 128 and 192 bits only decrypt the vectors")
    end

    # Returns [String] the data key of the first wrapped data key that one of the keys unwraps, or nil.
    def unwrap(wrapped_keys, context)
      wrapped_keys.each do |wrapped_key|
        next unless wrapped_key.provider_id == NAMESPACE

        @keys.each_pair do |name, key|
          prefix = name.b + TAG_AND_IV_LENGTHS
          info   = wrapped_key.provider_info
          next unless info.bytesize == prefix.bytesize + 12 && info.start_with?(prefix)

          data_key = decrypt(key, info.byteslice(-12, 12), context.serialize, wrapped_key.ciphertext)
          return data_key if data_key
        end
      end
      nil
    end

    private

    # Returns [String] the data key that the ciphertext and its tag hold, or nil when the tag does not verify.
    def decrypt(key, iv, aad, sealed)
      return if sealed.bytesize <= 16

      cipher           = OpenSSL::Cipher.new("aes-#{key.bytesize * 8}-gcm").decrypt
      cipher.key       = key
      cipher.iv        = iv
      cipher.auth_tag  = sealed.byteslice(-16, 16)
      cipher.auth_data = aad unless aad.empty?
      cipher.update(sealed.byteslice(0, sealed.bytesize - 16)) + cipher.final
    rescue OpenSSL::Cipher::CipherError
      nil
    end
  end

  # A keyring that asks each of the supplied keyrings in turn to unwrap a data key, as the keyring option does with
  # the names of registered keyrings, so that the check registers none.
  class EachKeyring
    def initialize(*keyrings)
      @keyrings = keyrings
    end

    def wrap(_data_key, _context)
      raise(NotImplementedError, "The keyrings only decrypt the vectors")
    end

    # Returns [String] the data key that the first of the keyrings unwraps, or nil.
    def unwrap(wrapped_keys, context)
      @keyrings.each do |keyring|
        data_key = keyring.unwrap(wrapped_keys, context)
        return data_key if data_key
      end
      nil
    end
  end

  # Checks every vector. Returns [true|false] whether every one passed.
  def self.passed?
    manifest = JSON.parse(File.read(File.join(folder, "manifest.json")))
    keys     = JSON.parse(File.read(File.join(folder, "keys.json")))["keys"]
    keyring  = keyring(keys.fetch("aes-256").fetch("material"))
    small    = SmallKeys.new(SMALL_KEYS.to_h { |name| [name, keys.fetch(name).fetch("material").unpack1("m0")] })
    counts   = Hash.new(0)
    failures = []
    manifest["tests"].each do |name, test|
      check(test, keyring, small).each { |outcome| counts[outcome] += 1 }
    rescue StandardError => e
      failures << "#{name}: #{e.class}: #{e.message}"
    end
    %i[verified decrypted verified_signed decrypted_signed].each do |outcome|
      failures << "#{counts[outcome]} messages #{outcome}, not #{RAW_AES_256_COUNT}" if counts[outcome] != RAW_AES_256_COUNT
    end

    report(manifest["tests"].size, counts, failures)
    failures.empty?
  end

  # Returns [IOStreams::Encrypted::Keyrings::RawAes] the raw AES keyring of the 256-bit key of the vectors, whose name
  # is that of the key.
  def self.keyring(key)
    IOStreams.keyring(:raw_aes, namespace: NAMESPACE, name: "aes-256", key: key)
  end

  # Returns [Array<Symbol>] what was checked of the vector. Raises when a check fails.
  def self.check(test, keyring, small)
    message  = File.binread(file(test["ciphertext"]))
    decrypts = test["result"].key?("output")
    outcomes = check_header(message, decrypts, test, keyring)
    return outcomes << :unsigned_only if test["decryption-method"] == "streaming-unsigned-only"

    outcomes << decrypt(message, test, EachKeyring.new(keyring, small), outcomes)
  end

  # Returns [Array<Symbol>] what was checked of the header of the message. Raises when a check fails.
  def self.check_header(message, decrypts, test, keyring)
    return [refused(message, decrypts)] unless message.getbyte(0) == IOStreams::Encrypted::Header::VERSION

    header = read(message, decrypts)
    return [header] if header.is_a?(Symbol)

    check_written_back(header, message, decrypts)
    return [:read] unless decrypts && aes_256_only?(test)

    verify(header, keyring)
    [:read, signed?(message) ? :verified_signed : :verified]
  end

  # Returns [Symbol] the outcome of decrypting the whole message with the keyring of the raw AES keys, given the
  # outcomes of checking its header. Raises when it decrypts otherwise than the vector says.
  def self.decrypt(message, test, keyring, outcomes)
    decrypts  = test["result"].key?("output")
    plaintext = read_whole(message, keyring)
    raise("A message that must not decrypt decrypted") unless decrypts

    expected = File.binread(file(test["result"]["output"]["plaintext"]))
    raise("The message decrypted to other plaintext") unless plaintext == expected

    decrypted(message, test)
  rescue IOStreams::Errors::Corrupt => e
    corrupt(decrypts, outcomes, e)
  rescue IOStreams::Errors::MissingKey => e
    raise("No keyring unwrapped the data key of a raw AES key: #{e.message}") if decrypts && raw_aes?(test)

    decrypts ? skipped(test) : :missing_key
  end

  # Returns [Symbol] the outcome of a message that decrypted to its plaintext, once it raises
  # `IOStreams::Errors::MissingKey` for the keyring of the same name as its key, with other key material.
  def self.decrypted(message, test)
    name = test["master-keys"].first["key"]
    return suited(message, :decrypted_small) unless name == "aes-256"

    begin
      read_whole(message, keyring(IOStreams.generate_key))
      raise("The message decrypted with other key material")
    rescue IOStreams::Errors::MissingKey
      suited(message, :decrypted)
    end
  end

  # Returns [String] the plaintext of the whole message, decrypted with the keyring.
  def self.read_whole(message, keyring)
    IOStreams::Encrypted::Reader.stream(StringIO.new(message), keyring: keyring, &:read)
  end

  # Returns [Symbol] the outcome of a message that raised `IOStreams::Errors::Corrupt`: one that must not decrypt, for
  # its signature, footer or public key, or otherwise, or one whose header is of version 1 or whose content is not
  # framed. Raises for any other message, which decrypts.
  def self.corrupt(decrypts, outcomes, error)
    return error.message.match?(/signature|footer/) ? :corrupt_signature : :corrupt unless decrypts
    return :not_read if outcomes.intersect?(%i[first_version not_framed])

    raise("The message raised, but it decrypts: #{error.message}")
  end

  # Returns [Symbol] the outcome, with "_signed" added for a message of the signed suite.
  def self.suited(message, outcome)
    signed?(message) ? :"#{outcome}_signed" : outcome
  end

  # Returns [true|false] whether the message is of version 2 in the signed suite.
  def self.signed?(message)
    message.start_with?(SIGNED)
  end

  # Returns [true|false] whether one raw AES key of 256 bits alone unwraps the data key of the message.
  def self.aes_256_only?(test)
    master_keys = test["master-keys"]
    master_keys.size == 1 && master_keys.first["type"] == "raw" && master_keys.first["key"] == "aes-256"
  end

  # Returns [true|false] whether the first key that unwraps the data key of the message is a raw AES key, of which the
  # keyrings here hold every one.
  def self.raw_aes?(test)
    key = test["master-keys"].first
    key["type"] == "raw" && key["key"].start_with?("aes-")
  end

  # Returns [Symbol] why the message, which decrypts, was skipped: the kind of key that unwraps its data key, of which
  # IOStreams holds no keyring here.
  def self.skipped(test)
    key = test["master-keys"].first
    return :skipped_kms if key["type"].start_with?("aws-kms")
    return :skipped_rsa if key["key"].start_with?("rsa")

    raise("No keyring here for the key #{key['key']}")
  end

  # Returns [IOStreams::Encrypted::Header] the header of a message of version 2, or [Symbol] the outcome when it raises
  # `IOStreams::Errors::Corrupt`, which only a message that must not decrypt, or one that is not framed, may do.
  def self.read(message, decrypts)
    IOStreams::Encrypted::Header.read(StringIO.new(message))
  rescue IOStreams::Errors::Corrupt => e
    return :refused unless decrypts
    return :not_framed if e.message.include?("not framed")

    raise("The header raised, but the message decrypts: #{e.message}")
  end

  # Returns [Symbol] the outcome of a message that is not in version 2 of the message format, which must raise
  # `IOStreams::Errors::Corrupt`: a message of version 1, or one that must not decrypt.
  def self.refused(message, decrypts)
    version = message.getbyte(0)
    raise("A message of version #{version.inspect} decrypts") if decrypts && version != 1

    IOStreams::Encrypted::Header.read(StringIO.new(message))
    raise("A message of version #{version.inspect} was read")
  rescue IOStreams::Errors::Corrupt => e
    return :refused unless decrypts
    return :first_version if e.message.include?("version 1")

    raise("A message of version 1 raised: #{e.message}")
  end

  # Raises unless the header writes back to the bytes that the message starts with, and its encryption context
  # serializes to the same bytes again, as the SDK sorted them for a message that decrypts.
  def self.check_written_back(header, message, decrypts)
    written = header.body + header.tag
    raise("The header is written back otherwise") unless written == message.byteslice(0, written.bytesize)

    context = header.context
    unless IOStreams::Encrypted::Context.parse(context.serialize) == context
      raise("The encryption context is parsed back otherwise")
    end
    return unless decrypts
    return if IOStreams::Encrypted::Context.new(context.to_h).serialize == context.serialize

    raise("The encryption context is not serialized in the order of the SDK")
  end

  # Raises unless the data key that the raw AES keyring unwraps verifies the commitment and the tag of the header, and
  # another data key raises `IOStreams::Errors::Corrupt`.
  def self.verify(header, keyring)
    data_key = keyring.unwrap(header.wrapped_keys, header.context)
    raise("The raw AES keyring of the 256-bit key unwrapped no data key") unless data_key

    frame_key = header.frame_key(data_key)
    raise("The frame key is not #{IOStreams::Encrypted::Cipher::KEY_LENGTH} bytes") unless frame_key.bytesize == 32

    other = data_key.dup
    other.setbyte(0, other.getbyte(0) ^ 1)
    begin
      header.frame_key(other)
    rescue IOStreams::Errors::Corrupt
      return
    end
    raise("Another data key verified the header")
  end

  # Prints the failures, and the number of vectors of each outcome.
  def self.report(total, counts, failures)
    failures.first(20).each { |failure| puts failure }
    puts "... #{failures.size - 20} more failures" if failures.size > 20
    puts "#{total} messages of AWS's decrypt test vectors (python-2.3.0, Apache License 2.0):"
    puts "  #{counts[:read]} headers of version 2 read and written back byte for byte, of which #{counts[:verified]} " \
         "of suite 0x0478 and #{counts[:verified_signed]} of the signed suite 0x0578, with a 256-bit raw AES key, " \
         "verified with the data key that its raw AES keyring unwraps"
    puts "  #{counts[:not_framed]} headers of version 2 whose content is not framed, which IOStreams does not read, " \
         "raised Corrupt"
    puts "  #{counts[:first_version]} messages of version 1 raised Corrupt"
    puts "  #{counts[:refused]} messages that must not decrypt raised Corrupt in their header"
    puts "Decrypted whole with the raw AES keyring of the 256-bit key, and of the keys of 128 and 192 bits:"
    puts "  #{counts[:decrypted]} messages of suite 0x0478 and #{counts[:decrypted_signed]} of the signed suite 0x0578, " \
         "verifying their signature, decrypted to their plaintext with the 256-bit key, and raised MissingKey with " \
         "other key material"
    puts "  #{counts[:decrypted_small]} messages of suite 0x0478 and #{counts[:decrypted_small_signed]} of the signed " \
         "suite 0x0578 decrypted to their plaintext with a key of 128 or 192 bits"
    puts "  #{counts[:not_read]} messages of version 1, or not framed, raised Corrupt"
    puts "  Of the other messages, which must not decrypt, mostly copies of a signed message with one bit flipped or cut " \
         "short: #{counts[:corrupt_signature]} raised Corrupt for their signature, footer or public key, " \
         "#{counts[:corrupt]} Corrupt otherwise, and #{counts[:missing_key]} MissingKey, for a wrapped data key or an " \
         "encryption context that was changed"
    puts "  Skipped, with no keyring here of the key that unwraps their data key: #{counts[:skipped_kms]} of an AWS " \
         "KMS key, #{counts[:skipped_rsa]} of an RSA key; and #{counts[:unsigned_only]} that must raise only when " \
         "read in a mode that reads only unsigned messages, which IOStreams does not have"
    puts "  #{failures.size} #{failures.size == 1 ? 'failure' : 'failures'}"
  end

  # Returns [String] the path of a file that the manifest names, such as "file://ciphertexts/<uuid>".
  def self.file(uri)
    path = File.expand_path(uri.delete_prefix("file://"), folder)
    raise("#{uri} is not within the vectors") unless path.start_with?("#{folder}/")

    path
  end

  # Returns [String] the folder of the vectors of the commit, downloading them first unless they are already.
  def self.folder
    @folder ||= begin
      folder = File.join(ROOT, COMMIT)
      download(folder) unless File.directory?(folder)
      folder
    end
  end

  # Downloads the archive of the vectors at the commit, checks its digest, and extracts it into the folder.
  def self.download(folder)
    puts "Downloading AWS's decrypt test vectors at #{COMMIT}"
    archive = fetch(URI("https://raw.githubusercontent.com/awslabs/aws-encryption-sdk-test-vectors/#{COMMIT}/#{ARCHIVE}"))
    digest  = Digest::SHA256.hexdigest(archive)
    raise("The archive of the test vectors has the SHA-256 digest #{digest}, not #{SHA256}") unless digest == SHA256

    partial = "#{folder}.partial"
    FileUtils.rm_rf(partial)
    FileUtils.mkdir_p(partial)
    Zip::File.open_buffer(StringIO.new(archive)) do |zip|
      zip.each do |entry|
        next unless entry.file?

        # A name that leaves the folder, such as by "..", which a damaged or altered archive could hold, is skipped.
        target = File.expand_path(entry.name, partial)
        next unless target.start_with?("#{File.expand_path(partial)}/")

        FileUtils.mkdir_p(File.dirname(target))
        File.binwrite(target, entry.get_input_stream.read)
      end
    end
    FileUtils.mv(partial, folder)
  end

  # Returns [String] the body of the url, following redirects.
  def self.fetch(uri, redirects = 5)
    response = Net::HTTP.get_response(uri)
    case response
    when Net::HTTPSuccess then response.body
    when Net::HTTPRedirection
      raise "Too many redirects downloading #{uri}" if redirects.zero?

      fetch(URI(response["location"]), redirects - 1)
    else
      raise "Downloading #{uri} failed: #{response.code} #{response.message}"
    end
  end
end
