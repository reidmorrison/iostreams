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
# It checks what `IOStreams::Encrypted` reads so far, the header of a message, without decrypting its frames:
# - The header of each message in version 2 of the message format is read, written back byte for byte, and its
#   encryption context serialized to the same bytes again, or it raises `IOStreams::Errors::Corrupt`, which only a
#   message that must not decrypt, or one whose content is not framed, which IOStreams does not read, may do.
# - A message in version 1 of the message format, or that is not one at all, raises `IOStreams::Errors::Corrupt`.
# - For each message of suite 0x0478 with framed content whose data key a 256-bit raw AES key wraps, the data key is
#   unwrapped as a raw AES keyring unwraps it, and the commitment and the tag of the header verify with it, while
#   another data key raises `IOStreams::Errors::Corrupt`.
module EncryptedVectors
  # The commit of https://github.com/awslabs/aws-encryption-sdk-test-vectors whose vectors are read.
  COMMIT = "b6a6c91e62cc67f891b5dc3d11b0f047d10baf76"

  # The archive of the vectors within the repository.
  ARCHIVE = "vectors/awses-decrypt/python-2.3.0.zip"

  # The SHA-256 digest of the archive at the commit.
  SHA256 = "99b01e3bd61dfec2fc945392a0e374f510d055229fe6bb8d14ef993527164b05"

  # Where the vectors are downloaded to, once for each commit.
  ROOT = File.expand_path("../tmp/encrypted_vectors", __dir__)

  # The number of messages of suite 0x0478 whose data key a 256-bit raw AES key wraps, and whose content is framed:
  # 4 more of that suite and key are not framed.
  RAW_AES_256_COUNT = 16

  # Checks every vector. Returns [true|false] whether every one passed.
  def self.passed?
    manifest = JSON.parse(File.read(File.join(folder, "manifest.json")))
    keys     = JSON.parse(File.read(File.join(folder, "keys.json")))["keys"]
    counts   = Hash.new(0)
    failures = []
    manifest["tests"].each do |name, test|
      check(test, keys).each { |outcome| counts[outcome] += 1 }
    rescue StandardError => e
      failures << "#{name}: #{e.class}: #{e.message}"
    end
    verified = counts[:verified]
    if verified != RAW_AES_256_COUNT
      failures << "#{verified} messages verified with a 256-bit raw AES key, not #{RAW_AES_256_COUNT}"
    end

    report(manifest["tests"].size, counts, failures)
    failures.empty?
  end

  # Returns [Array<Symbol>] what was checked of the vector. Raises when a check fails.
  def self.check(test, keys)
    message  = File.binread(file(test["ciphertext"]))
    decrypts = test["result"].key?("output")
    return [refused(message, decrypts)] unless message.getbyte(0) == IOStreams::Encrypted::Header::VERSION

    header = read(message, decrypts)
    return [header] if header.is_a?(Symbol)

    check_written_back(header, message, decrypts)
    return [:read] unless decrypts && raw_aes_256?(header, test)

    verify(header, keys)
    %i[read verified]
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

  # Returns [true|false] whether the message is of suite 0x0478, and decrypts with one raw AES key of 256 bits.
  def self.raw_aes_256?(header, test)
    master_keys = test["master-keys"]
    header.suite == IOStreams::Encrypted::Suite::COMMIT_KEY && master_keys.size == 1 &&
      master_keys.first["type"] == "raw" && master_keys.first["key"] == "aes-256"
  end

  # Raises unless the data key that the raw AES key unwraps verifies the commitment and the tag of the header, and
  # another data key raises `IOStreams::Errors::Corrupt`.
  def self.verify(header, keys)
    data_key  = unwrap(header, keys.fetch("aes-256").fetch("material").unpack1("m0"), "aes-256")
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

  # Returns [String] the data key, unwrapped as a raw AES keyring of the AWS Encryption SDK unwraps it, for this check
  # only: a raw AES keyring's wrapped key has the namespace of its key as its provider ID, and as its provider
  # information the name of its key, the length of its tag in bits and of its IV in bytes, each in 4 bytes, and the IV,
  # and AES-GCM wraps the data key with the serialized encryption context as associated data.
  def self.unwrap(header, key, key_name)
    info_prefix = key_name.b + [128, 12].pack("NN")
    wrapped     = header.wrapped_keys.find do |wrapped_key|
      wrapped_key.provider_info.start_with?(info_prefix) &&
        wrapped_key.provider_info.bytesize == info_prefix.bytesize + IOStreams::Encrypted::Cipher::IV_LENGTH
    end
    raise("No wrapped data key of the raw AES key #{key_name}") unless wrapped

    IOStreams::Encrypted::Cipher.open(
      key: key, iv: wrapped.provider_info.byteslice(info_prefix.bytesize, 12), aad: header.context.serialize,
      sealed: wrapped.ciphertext
    )
  end

  # Prints the failures, and the number of vectors of each outcome.
  def self.report(total, counts, failures)
    failures.first(20).each { |failure| puts failure }
    puts "... #{failures.size - 20} more failures" if failures.size > 20
    puts "#{total} messages of AWS's decrypt test vectors (python-2.3.0, Apache License 2.0):"
    puts "  #{counts[:read]} headers of version 2 read and written back byte for byte, of which #{counts[:verified]}, " \
         "of suite 0x0478 with a 256-bit raw AES key, verified with their data key"
    puts "  #{counts[:not_framed]} headers of version 2 whose content is not framed, which IOStreams does not read, " \
         "raised Corrupt"
    puts "  #{counts[:first_version]} messages of version 1 raised Corrupt"
    puts "  #{counts[:refused]} messages that must not decrypt raised Corrupt in their header"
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
