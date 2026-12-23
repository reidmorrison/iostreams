# frozen_string_literal: true

require "fileutils"
require "json"

# Checks `.encrypted` against Python's aws-encryption-sdk (Apache License 2.0) in both directions, with a raw AES key:
# Python encrypts messages of sizes around its frame boundaries, in the unsigned suite 0x0478, the signed suite 0x0578,
# and its default suite, which is the signed one, then IOStreams reads them, verifying the signature of those that are
# signed, and writes its own, in frame lengths that include 1000, which Python's writer refuses, as it is not a multiple
# of 128, and Python then decrypts them. Each side also raises for the other's message cut short at a frame and for one
# with a flipped bit, and IOStreams for a signed message with a flipped bit in its signature or the length of it, without
# its footer, or with a byte after it. It needs Python 3, so it runs on demand, before each release, rather than in CI:
#
#   bundle exec rake encrypted_interop
#
# It makes a virtual environment in tmp/encrypted_interop/venv with the pinned versions of REQUIREMENTS on its first
# run, and reuses it, unless PY names a Python that already has them, such as `PY=~/venv/bin/python`.
module EncryptedInterop
  # The Python packages, at the versions checked.
  REQUIREMENTS = %w[aws-encryption-sdk==4.0.7 cryptography==51.0.1].freeze

  # Where the virtual environment and the messages of a run are written.
  ROOT = File.expand_path("../tmp/encrypted_interop", __dir__)

  # The Python side of the check.
  SCRIPT = File.expand_path("encrypted_interop.py", __dir__)

  # The frame length that Python writes, which must be a multiple of 128 there.
  PYTHON_FRAME_LENGTH = 4096

  # Sizes of plaintext around Python's frame boundaries.
  PYTHON_SIZES = [0, 1, 4095, 4096, 4097, 8192, 10_000, 100_000].freeze

  # The frame lengths that IOStreams writes, with the sizes of plaintext written in each: nil is the default.
  FRAME_LENGTHS = {
    4096 => [0, 1, 4095, 4096, 4097, 10_000],
    1000 => [1, 999, 1000, 1001, 10_000],
    nil  => [0, 65_535, 65_536, 65_537, 200_000]
  }.freeze

  # The encryption context of every message.
  CONTEXT = {"purpose" => "iostreams interop", "file" => "sample.csv"}.freeze

  # The bytes in a final frame besides its plaintext: its marker, sequence number, IV, length and tag.
  FINAL_FRAME_OVERHEAD = 4 + 4 + 12 + 4 + 16

  # The suites that Python writes: the unsigned one, the signed one, and its default, which must be the signed one.
  PYTHON_SUITES = %w[unsigned signed default].freeze

  # Runs the check. Returns [true|false] whether every check passed.
  def self.passed?
    python = python()
    dir    = File.join(ROOT, "messages")
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    key = IOStreams.generate_key
    File.write(File.join(dir, "settings.json"), JSON.generate(settings(key)))
    keyring = IOStreams.keyring(:raw_aes, namespace: "iostreams-interop", name: "files-2026-12", key: key)

    raise("Python did not encrypt the messages") unless run(python, "encrypt", dir)

    failures = read_python(dir, keyring) + reject_python(dir, keyring)
    write(dir, keyring)
    failures << "Python did not decrypt every message, or decrypted a damaged one" unless run(python, "decrypt", dir)

    failures.each { |failure| puts failure }
    puts "#{RUBY_ENGINE} #{RUBY_VERSION}: #{failures.empty? ? 'every check passed' : "#{failures.size} failed"}"
    failures.empty?
  end

  # Returns [Hash] what the Python side reads from settings.json.
  def self.settings(key)
    {
      "key" => key, "namespace" => "iostreams-interop", "name" => "files-2026-12", "context" => CONTEXT,
      "frame_length" => PYTHON_FRAME_LENGTH, "sizes" => PYTHON_SIZES
    }
  end

  # Returns [String] the plaintext of the size, the same bytes as `sample` in the Python side.
  def self.sample(size)
    Array.new(size) { |i| ((i * 7) + 3) % 256 }.pack("C*")
  end

  # Returns [Array<String>] the failures of reading the messages that Python wrote, each of which must decrypt to its
  # plaintext, those of its default suite being signed.
  def self.read_python(dir, keyring)
    PYTHON_SIZES.product(PYTHON_SUITES).flat_map do |size, suite|
      name      = "py_#{suite}_#{size}.encrypted"
      plaintext = read(IOStreams.path(dir, name), keyring)
      signed    = File.open(File.join(dir, name), "rb") { |file| IOStreams::Encrypted::Header.read(file).suite.signed? }
      puts "#{RUBY_ENGINE} read #{name}: #{plaintext == sample(size) ? 'ok' : 'other plaintext'}#{', signed' if signed}"
      failures = plaintext == sample(size) ? [] : ["#{name} decrypted to other plaintext"]
      failures << "#{name} is not signed" if suite != "unsigned" && !signed
      failures
    rescue StandardError => e
      ["#{name}: #{e.class}: #{e.message}"]
    end
  end

  # Returns [Array<String>] the failures of reading a message that Python wrote, unsigned or signed, cut short at a
  # frame or with a flipped bit, and a signed one with a flipped bit in its signature or the length of it, without its
  # footer, or with a byte after it, each of which must raise Corrupt.
  def self.reject_python(dir, keyring)
    final = 10_000 % PYTHON_FRAME_LENGTH
    %w[unsigned signed].flat_map do |suite|
      message = File.binread(File.join(dir, "py_#{suite}_10000.encrypted"))
      footer  = suite == "signed" ? footer_size(message) : 0
      damaged = {
        "cut short at a frame" => message.byteslice(0, message.bytesize - footer - FINAL_FRAME_OVERHEAD - final),
        "with a flipped bit"   => flip(message)
      }
      damaged.merge!(damaged_footers(message, footer)) if suite == "signed"
      damaged.flat_map do |damage, bytes|
        name = "py_#{suite}_10000 #{damage.tr(' ', '_')}.encrypted"
        File.binwrite(File.join(dir, name), bytes)
        expect_corrupt(IOStreams.path(dir, name), keyring, "#{RUBY_ENGINE} read py_#{suite}_10000 #{damage}")
      end
    end
  end

  # Returns [Hash<String, String>] copies of the signed message whose footer, of the supplied size, was changed.
  def self.damaged_footers(message, footer)
    {
      "with a flipped bit in its signature"        => flip(message, message.bytesize - 10),
      "with a flipped bit in its signature length" => flip(message, message.bytesize - footer + 1),
      "without its footer"                         => message.byteslice(0, message.bytesize - footer),
      "with a byte after its footer"               => "#{message}\0".b
    }
  end

  # Returns [Integer] the number of bytes of the footer that ends the signed message: the length of its signature, in
  # 2 bytes, then the signature, the DER of an ECDSA signature of P-384, of up to 104 bytes.
  def self.footer_size(message)
    size = (8..104).find { |length| message.byteslice(-length - 2, 2).unpack1("n") == length }
    raise("The signed message ends without a footer") unless size

    size + 2
  end

  # Writes a message for each frame length and size, and a damaged copy of one, then lists them in written.json for
  # the Python side.
  def self.write(dir, keyring)
    messages = FRAME_LENGTHS.flat_map do |frame_length, sizes|
      sizes.map do |size|
        name    = "rb_#{frame_length || 'default'}_#{size}.encrypted"
        options = {keyring: keyring, context: CONTEXT}
        options[:frame_length] = frame_length if frame_length
        IOStreams.path(dir, name).option(:encrypted, **options).writer do |io|
          sample(size).bytes.each_slice(777) { |part| io.write(part.pack("C*")) }
        end
        {"file" => name, "size" => size, "frame_length" => frame_length || 65_536}
      end
    end
    message = File.binread(File.join(dir, "rb_4096_10000.encrypted"))
    final   = 10_000 % 4096
    File.binwrite(File.join(dir, "rb_cut_short.encrypted"), message.byteslice(0, message.bytesize - FINAL_FRAME_OVERHEAD - final))
    File.binwrite(File.join(dir, "rb_flipped_bit.encrypted"), flip(message))
    damaged = {"rb_cut_short.encrypted"   => "read rb_4096_10000 cut short at a frame",
               "rb_flipped_bit.encrypted" => "read rb_4096_10000 with a flipped bit"}
    File.write(File.join(dir, "written.json"), JSON.generate("messages" => messages, "damaged" => damaged))
    puts "#{RUBY_ENGINE} wrote #{messages.size} messages"
  end

  # Returns [String] the plaintext of the message at the path, which must hold the encryption context.
  def self.read(path, keyring)
    path.option(:encrypted, keyring: keyring, context: CONTEXT).reader { |io| io.read.b }
  end

  # Returns [Array<String>] a failure unless reading the path raises Corrupt, whose message holds the text when given.
  def self.expect_corrupt(path, keyring, label, text = nil)
    read(path, keyring)
    ["#{label}: decrypted"]
  rescue IOStreams::Errors::Corrupt => e
    puts "#{label}: raised Corrupt: #{e.message}"
    text.nil? || e.message.include?(text) ? [] : ["#{label}: #{e.message}"]
  end

  # Returns [String] a copy of the message with one bit flipped, by default in the middle of its frames.
  def self.flip(message, offset = message.bytesize / 2)
    message.dup.tap { |bytes| bytes.setbyte(offset, bytes.getbyte(offset) ^ 1) }
  end

  # Runs the Python side. Returns [true|false] whether it succeeded.
  def self.run(python, command, dir)
    system(python, "-I", SCRIPT, command, dir)
  end

  # Returns [String] the Python to run: PY, or that of the virtual environment, which it makes on the first run, and
  # again whenever REQUIREMENTS change or an install did not finish.
  def self.python
    return ENV["PY"] if ENV["PY"]

    venv      = File.join(ROOT, "venv")
    python    = File.join(venv, "bin", "python")
    installed = File.join(venv, "installed.txt")
    return python if File.exist?(installed) && File.read(installed) == REQUIREMENTS.join("\n")

    puts "Making a Python virtual environment in #{venv}"
    FileUtils.rm_rf(venv)
    system("python3", "-m", "venv", venv, exception: true)
    system(python, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", *REQUIREMENTS, exception: true)
    File.write(installed, REQUIREMENTS.join("\n"))
    python
  end
end
