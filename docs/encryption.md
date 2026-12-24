---
layout: default
title: Encryption
heading: Encrypted Files with AES-256-GCM
description: >-
  Encrypting your own files with .encrypted: AES-256-GCM in frames, a new data key for every file, keyrings that
  wrap it, naming and rotating keys, the encryption context, and files compatible with the AWS Encryption SDK.
---

**Contents**

* TOC
{:toc}

A file named `.encrypted` is encrypted with AES-256-GCM, in frames that are each authenticated, with a new random data
key for every file. IOStreams generates the data key, and a keyring that your application registers wraps it with a
key of yours, such as a key kept in a secrets manager. The wrapped data key is stored in the file's header, so nothing
is stored for a file outside the file itself, and only a holder of your key can read it.

`.encrypted` files are compatible with the AWS Encryption SDK, so a program in another language can decrypt a file
that IOStreams wrote, and IOStreams can read a file that it encrypted, see
[Other languages and the AWS Encryption CLI](#other-languages-and-the-aws-encryption-cli). No gem is needed: Ruby's
`openssl` encrypts on MRI, and the JDK on JRuby. Only some keyrings need a gem, such as an AWS KMS keyring, which
needs `aws-sdk-kms`.

## Quick start

A raw AES keyring wraps each file's data key with an AES key of 256 bits. Generate the key once, and keep it where your
application keeps its other secrets, such as a secrets manager or an environment variable:

~~~ruby
IOStreams.generate_key
# => "IvVKr6HNyf/7FLosOfwlOYDMCTZLKYZ8SGchYCJw0+Q="
~~~

As your application starts, such as in `config/initializers/iostreams.rb` in a Rails application, register a keyring
of that key as `:default`, the keyring that writes files:

~~~ruby
keyring = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: ENV.fetch("FILES_KEY"))
IOStreams.register_keyring(:default, keyring)
~~~

Then name a file `.encrypted`, and read and write it as any other file:

~~~ruby
IOStreams.path("people.csv.encrypted").writer(:hash) do |io|
  io << {"name" => "Jack Jones", "login" => "jjones"}
  io << {"name" => "Jill Smith", "login" => "jsmith"}
end

IOStreams.path("people.csv.encrypted").each(:hash) do |record|
  p record
end
# => {"name" => "Jack Jones", "login" => "jjones"}
# => {"name" => "Jill Smith", "login" => "jsmith"}
~~~

Encrypted data does not compress, so to compress a file as well, name it `.gz.encrypted`, which compresses the data
before it is encrypted. A path on any store works the same way:

~~~ruby
IOStreams.path("s3://my-bucket/exports/people.csv.gz.encrypted").writer(:hash) do |io|
  io << {"name" => "Jack Jones", "login" => "jjones"}
end
~~~

The file is encrypted as it is written, a frame of 64 KiB at a time, so a file of any size is encrypted and decrypted
without holding it in memory, and its plaintext is never written to the store. Every frame but the last holds exactly
its frame length of data, 64 KiB by default, so `io.flush` within the block flushes the frames written so far to the
file, but the data written since the last of them, up to the frame length, is not in the file until more data follows
it, or the block ends. `io.close` within the block writes the final frame at once, so the file is complete, see
[Flushing and closing](extensions#flushing-and-closing).

## Choosing encryption

| You need to | Use |
|-------------|-----|
| Encrypt files that stay within your organization, with keys in KMS or a secrets store | `.encrypted` |
| Send files to another organization, or receive files from one | [`.pgp`](pgp) |
| Read files written by Symmetric Encryption | [`.enc`](extensions#symmetric-encryption) |

`.encrypted` is for files within your organization. It uses one key of yours to encrypt and to decrypt, so it suits
files that your own applications write and read. Anyone who can decrypt a file can also change it, so that your
applications accept the changed file, even a role that may only decrypt with an AWS KMS key, see
[AWS KMS keyrings](#aws-kms-keyrings), so let only those read the files that you would trust to write them. PGP is
recommended for files sent between organizations, since a partner who should be able to read a file should not hold your
key. PGP encrypts with the partner's public key, so only their private key decrypts it, and signs with your private key,
so they can check that the file came from you.

`.enc` files keep working as before. To write `.encrypted` files instead, with your Symmetric Encryption keys or new
ones, see [Moving from `.enc`](#moving-from-enc).

## Keyrings

A keyring holds a key of your application's, and wraps each file's data key with it. Several keyrings can wrap the same
data key, and any one of them then reads the file. IOStreams has these types of keyring built in, which
`IOStreams.keyring` makes:

| Type | Wraps the data key with | Read in other languages by |
|------|-------------------------|----------------------------|
| `:raw_aes` | An AES key of 256 bits that you keep, see [Raw AES keyrings](#raw-aes-keyrings) | Every AWS Encryption SDK, with a Raw AES keyring of the same namespace, name and key |
| `:symmetric_encryption` | The ciphers that the symmetric-encryption gem is configured with, as for `.enc` files, see [Symmetric Encryption keyrings](#symmetric-encryption-keyrings) | None: only Ruby, with the same Symmetric Encryption configuration |
| `:aws_kms` | A key of AWS KMS, see [AWS KMS keyrings](#aws-kms-keyrings) | Every AWS Encryption SDK, with an AWS KMS keyring of the same key, and the AWS Encryption CLI |

Register each keyring under a name once, as your application starts:

~~~ruby
IOStreams.register_keyring(:default, keyring)
~~~

Writing a file uses the keyring registered as `:default`, unless the `keyring` option names others, and reading a file
asks every registered keyring, unless the `keyring` option names some, see [Options](#options). Registering a keyring
under a name that is already registered replaces it.

### Raw AES keyrings

A raw AES keyring wraps the data key with AES-256-GCM and a key that you supply, and works anywhere, with no service to
call:

~~~ruby
keyring = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: ENV.fetch("FILES_KEY"))
~~~

* `namespace` says whose key it is, such as your company or application. It cannot start with `aws-kms`, which the
  AWS Encryption SDK reserves for AWS KMS keys.
* `name` is the identity of the key, which every file that it wraps a data key for records, so that a reader finds the
  key by it. Give each new key a new name, such as one with the date, see
  [Naming and rotating keys](#naming-and-rotating-keys).
* `key` is the Base64 text of 32 random bytes, which `IOStreams.generate_key` returns. Anything else, such as a
  password, or the Base64 text of a key of 128 or 192 bits, raises `ArgumentError`:

~~~ruby
IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: "secret")
# ArgumentError: The key of a raw AES keyring must be the Base64 text of 32 random bytes, such as
#   IOStreams.generate_key returns, not text that is not Base64
~~~

A keyring never shows its key, so it is safe to log, and a raw AES keyring is frozen:

~~~ruby
keyring.inspect
# => "#<IOStreams::Encrypted::Keyrings::RawAes namespace=\"acme\" name=\"files-2026-12\">"
~~~

Keep the key itself out of the source code and the logs, as you would a database password.

### Symmetric Encryption keyrings

An application that already encrypts `.enc` files with the
[symmetric-encryption](https://github.com/reidmorrison/symmetric-encryption) gem can wrap the data keys of
`.encrypted` files with the same keys, so that it needs no new secret, see [Moving from `.enc`](#moving-from-enc):

~~~ruby
IOStreams.register_keyring(:default, IOStreams.keyring(:symmetric_encryption))
~~~

It takes no arguments: it asks the gem's primary cipher to encrypt each file's data key, with a new random IV, and the
gem's own header, which records the version of the cipher. To read a file, the gem decrypts the data key with the
cipher of that version, among the primary and secondary ciphers of its configuration, so a key is rotated as Symmetric
Encryption rotates its keys: a new primary cipher writes new files, and the old one, kept as a secondary cipher, still
reads the files that it wrapped. A file whose cipher is not configured raises `MissingKey`, naming its version:

~~~
IOStreams::Errors::StreamFailure: No keyring unwraps a data key of the encrypted data, which is wrapped with the
Symmetric Encryption cipher of version 3: register a keyring of that key, see IOStreams.register_keyring. ...
~~~

* **Install and configure the gem first.** `IOStreams.keyring(:symmetric_encryption)` loads the gem, raising
  `LoadError` when it is not installed, and raises `SymmetricEncryption::ConfigError` when it has no cipher
  configured yet, such as before `SymmetricEncryption.load!`, before any file opens. Rails loads
  `config/symmetric-encryption.yml` before the initializers run, so register the keyring in an initializer. Should the
  gem's ciphers be removed once the keyring is built, writing a file with it raises `MissingKey`, which keeps the
  class of the gem's exception, as does reading a file that no other keyring unwraps.
* **Only Ruby reads its files,** with the same Symmetric Encryption configuration, since no AWS Encryption SDK has
  such a keyring. For files that other languages read too, wrap each one with a second keyring as well, such as a raw
  AES keyring, which any one of them then reads, see [Several keyrings on one file](#several-keyrings-on-one-file):

  ~~~ruby
  raw_aes = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: ENV.fetch("FILES_KEY"))
  IOStreams.register_keyring(:symmetric_encryption, IOStreams.keyring(:symmetric_encryption))
  IOStreams.register_keyring(:raw_aes, raw_aes)

  path = IOStreams.path("people.csv.encrypted")
  path.option(:encrypted, keyring: [:symmetric_encryption, :raw_aes])
  path.write("name,login\nJack Jones,jjones\n")
  ~~~

* **The file is encrypted with AES-256-GCM** in authenticated frames, whatever the gem's cipher, which only wraps its
  data key. A wrapped data key is as strong as that cipher. The gem's default, AES-256-CBC, does not detect a change
  to it, but the file does: a wrapped data key that was changed either does not decrypt, which raises `MissingKey`,
  or decrypts to another data key, which the file's key commitment rejects as `Corrupt`. AES-256-GCM, which
  symmetric-encryption 5 generates new keys for, detects it, so a wrapped data key that was changed does not decrypt,
  which raises `MissingKey`. Unlike a raw AES keyring, it does not authenticate the encryption context with the
  wrapped data key, though the file's header still authenticates it.
* **Your application's other values are not data keys.** The same keys encrypt your application's own values, such
  as encrypted attributes, whose ciphertext someone may be able to read, and a ciphertext of a value that they know,
  in a file that they wrote, would let them choose its data key, and so its contents, without holding a key. So the
  keyring encrypts a fixed marker after each data key, which no text holds, and unwraps only a data key followed by
  it. The gem's header can also name a key, a cipher or compression, which the gem obeys, so the keyring unwraps only
  a header of the form that it writes itself. That leaves, under `aes-256-cbc` or `aes-256-gcm`, a ciphertext of
  binary data that ends in the marker, or, under a cipher in a stream mode such as `aes-256-cfb`, ciphertexts of a few
  values that someone knows. Where someone who can obtain such ciphertexts can also write to the store, read the files
  with a raw AES keyring alone, such as with `keyring: :raw_aes`.
* **The gem must decrypt what it encrypts.** The keyring works with symmetric-encryption 4.6 and 5.0. 4.6 encrypts
  with `aes-256-gcm`, but does not keep its tag, so it cannot decrypt the result, while 5.0 keeps the tag and checks
  it, so from 5.0, `aes-256-gcm`, the cipher of the keys that it generates, wraps data keys too, and detects a change
  to one. The keyring decrypts each data key that it wraps before the file is written, and raises `ArgumentError` when
  the gem does not return it, so that it never writes a file that cannot be read. A data key that `aes-256-cbc` wraps
  reads with either version, but one that `aes-256-gcm` wraps reads only with 5.0, so that 4.6 raises `MissingKey` for
  its file, naming the version of the cipher: move every server that reads the files to symmetric-encryption 5.0
  before `aes-256-gcm` becomes the primary cipher.

### AWS KMS keyrings

An AWS KMS keyring wraps the data key with a key of
[AWS Key Management Service](https://docs.aws.amazon.com/kms/latest/developerguide/overview.html) (KMS), so the key
itself never leaves KMS, and AWS's IAM decides who may use it. Add the `aws-sdk-kms` gem to your application's Gemfile,
since IOStreams does not depend on it:

~~~ruby
gem "aws-sdk-kms"
~~~

Then build the keyring with the ARN of the key:

~~~ruby
keyring = IOStreams.keyring(:aws_kms, key_id: "arn:aws:kms:us-east-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab")
IOStreams.register_keyring(:default, keyring)
~~~

* `key_id` is the ARN of the key, which every file that it wraps a data key for records, so that a reader finds the key
  by it. An alias, such as `alias/acme-files`, or the ARN of an alias, or the ID of a key, also writes files, but the
  file records the ARN of the key that the alias named at the time, so only a keyring of that key ARN reads it, as in
  every AWS Encryption SDK. Name the key by its key ARN to read and write with the same keyring.
* `client` is the `Aws::KMS::Client` that makes the requests, for credentials, a region or an endpoint of your own,
  or a stubbed client in tests. By default, IOStreams makes a client for the region of the ARN, with the credentials
  that the AWS SDK finds in its environment, such as those of an IAM role.
* `grant_tokens` is an Array of grant tokens that each request supplies, for a grant that KMS may not have made
  effective yet.

AWS rotates the material of a KMS key without changing its ARN, so a key that rotates automatically needs no change to
the keyring, and files written before a rotation still read.

**Permissions.** Writing a file needs permission for `kms:Encrypt` on the key, and reading one for `kms:Decrypt`. They
decide who can read files, but not who can change them. Reading a file unwraps its data key, and the data key is all
that it takes to change the file: a role that may only `kms:Decrypt` can change any frame of a file that it can read,
or replace them all, and every reader of the file still accepts it. It needs no `kms:Encrypt`, and when several
keyrings wrap the file, the key of any one of them is enough to change it for the readers of the others.

A [signed file](#signed-files), which the AWS Encryption SDKs write by default, but IOStreams does not, limits this.
Reading the whole file rejects a changed frame, since the signature no longer verifies, but only once your block has
processed every frame but the final one. A [range](#reading-a-range-of-a-file) of it does not verify the signature, so
it accepts a frame that such a role changed. Give `kms:Decrypt` only to programs that you would also trust to write the
files, which is another reason why `.encrypted` is for files within your organization, see
[Choosing encryption](#choosing-encryption).

**Encryption context.** The keyring sends the file's [encryption context](#encryption-context) to KMS as the KMS
encryption context, which KMS authenticates with the data key, so a data key is unwrapped only for a file with the
same context. AWS CloudTrail records it with each request, and a key policy or IAM policy can require a pair of it,
such as a policy that lets a role decrypt only the files of one tenant:

~~~json
{
  "Effect": "Allow",
  "Action": "kms:Decrypt",
  "Resource": "arn:aws:kms:us-east-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab",
  "Condition": {
    "StringEquals": {
      "kms:EncryptionContext:tenant": "42"
    }
  }
}
~~~

**One request to KMS for every file** written or read, since each file has its own data key. KMS charges for each
request, and limits how many it handles each second, so a job that reads or writes thousands of small files makes
thousands of requests, which a raw AES keyring avoids, since it wraps each data key itself. To read a file that both
keyrings wrap without a request to KMS, name the raw AES keyring with the `keyring` option, see
[Choosing the keyrings that read a file](#choosing-the-keyrings-that-read-a-file).

**Other languages.** Every AWS Encryption SDK reads the files with an AWS KMS keyring of the same key ARN, and so does
the AWS Encryption CLI, see [Other languages and the AWS Encryption CLI](#other-languages-and-the-aws-encryption-cli):

~~~
aws-encryption-cli --decrypt-unsigned --input people.csv.encrypted --output . \
  --wrapping-keys key=arn:aws:kms:us-east-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab \
  --encryption-context tenant=42 --metadata-output ~/metadata
~~~

**Failures.** A request that KMS refuses, such as for a key that the credentials may not use, that is disabled or does
not exist, or without credentials, raises the exception of the AWS SDK, such as
`Aws::KMS::Errors::AccessDeniedException`, tagged as `IOStreams::Errors::MissingKey`, since the file cannot be read or
written until the configuration changes. KMS that cannot be reached, or that cannot handle the request at the time,
such as when it throttles requests, raises the exception tagged as `IOStreams::Errors::Unavailable`, once the AWS SDK
has retried it, so that a job can be retried later, see [Failures](#failures). When reading, either is raised only
when no other keyring unwraps a data key of the file. KMS wraps the data key once the file has been opened, so a
failure of KMS while writing discards what was written, as any failure during a write does, see
[Writing](streams#writing): a local file is removed, including an existing file that the write replaces, while nothing
is uploaded to S3, SFTP or HTTP, so an existing file there is kept.

The keyring holds its client, so build it once, as your application starts, and share it between threads.

### Several keyrings on one file

To let another key read a file as well, such as a key that an archive or an auditor holds, register a keyring of it,
and name both keyrings when writing:

~~~ruby
archive = IOStreams.keyring(:raw_aes, namespace: "acme", name: "archive-2026-12", key: ENV.fetch("ARCHIVE_KEY"))
IOStreams.register_keyring(:archive, archive)

path = IOStreams.path("people.csv.encrypted")
path.option(:encrypted, keyring: [:default, :archive])
path.writer(:hash) do |io|
  io << {"name" => "Jack Jones", "login" => "jjones"}
end
~~~

Each keyring wraps the same data key, and the file holds each wrapped copy, so a reader with either keyring reads the
file. A file can hold at most 16 wrapped data keys. Since every keyring unwraps the same data key, whoever holds any one
of the keys can also change the file for the readers of the others, so add only the keys of those that you would trust
to write the files, see [AWS KMS keyrings](#aws-kms-keyrings).

### Choosing the keyrings that read a file

By default, reading a file asks every registered keyring. Each wrapped data key in the file names the key that wrapped
it, so each keyring unwraps only a data key of its own key, and keys are never tried in turn. To read a file with only
some of them, name them with the `keyring` option:

~~~ruby
IOStreams.path("people.csv.encrypted").option(:encrypted, keyring: :archive).read
~~~

### Writing a keyring

A keyring is any object that answers `#wrap` and `#unwrap`, so a keyring of another key service, such as Google Cloud
KMS, Azure Key Vault or HashiCorp Vault, takes a few lines in your application:

* `#wrap(data_key, context)` receives the file's data key, 32 bytes, and its encryption context, and returns an
  `IOStreams::Encrypted::WrappedKey` that holds the data key as the keyring wrapped it, with a provider ID and provider
  information that identify the key that wrapped it.
* `#unwrap(wrapped_keys, context)` receives the wrapped data keys of a file, each an `IOStreams::Encrypted::WrappedKey`,
  and its encryption context, and returns the data key of the first one that it wrapped and can unwrap, or `nil` when
  none of them is its own, or when its key does not unwrap it.

The encryption context answers `#to_h` with its pairs, and `#serialize` with the bytes that the file holds, which a
keyring can authenticate with the data key, as a raw AES keyring does. For example, a keyring of a key service whose
client encrypts and decrypts a small value with a named key:

~~~ruby
class KeyServiceKeyring
  PROVIDER_ID = "acme-key-service"

  def initialize(client:, key_name:)
    @client   = client
    @key_name = key_name
  end

  def wrap(data_key, context)
    ciphertext = @client.encrypt(key_name: @key_name, plaintext: data_key, associated_data: context.serialize)
    IOStreams::Encrypted::WrappedKey.new(provider_id: PROVIDER_ID, provider_info: @key_name, ciphertext: ciphertext)
  rescue KeyService::ConnectionError => e
    raise(IOStreams::Errors::Unavailable.tag(e))
  end

  def unwrap(wrapped_keys, context)
    wrapped_keys.each do |wrapped_key|
      next unless wrapped_key.provider_id == PROVIDER_ID && wrapped_key.provider_info == @key_name.b

      return @client.decrypt(key_name: @key_name, ciphertext: wrapped_key.ciphertext, associated_data: context.serialize)
    rescue KeyService::InvalidCiphertext
      # Wrapped with other key material of the same name, or changed: this key does not unwrap it.
      next
    rescue KeyService::ConnectionError => e
      # The service cannot be reached: reading asks the other keyrings, and raises this when none unwraps a data key.
      raise(IOStreams::Errors::Unavailable.tag(e))
    end
    nil
  end

  # A path shows its options, so never show the client, or anything else that could hold a secret.
  def inspect
    "#<#{self.class.name} key_name=#{@key_name.inspect}>"
  end
end

IOStreams.register_keyring(:default, KeyServiceKeyring.new(client: key_service, key_name: "files-2026-12"))
~~~

Choose a provider ID of your own, which no other keyring uses. A program in another language reads the file when it
has a keyring that unwraps the same way.

* **Return `nil` when the key does not unwrap a data key,** such as one wrapped with other key material of the same
  name, rather than raising the exception of the service's gem, so that the other keyrings are asked, and reading
  raises `MissingKey` when none of them unwraps one.
* **Tag a failure of the service itself with its kind,** such as
  `raise(IOStreams::Errors::Unavailable.tag(exception))` for a service that cannot be reached, so that callers rescue
  it as they rescue the failures of IOStreams, see [Errors](errors). Reading then still asks the other keyrings, and
  raises the failure only when none of them unwraps a data key, or the first `Unavailable` when several keyrings
  raised, since reading again later can succeed.
* **Give it an `#inspect` that never shows a secret,** since the `#inspect` of a path shows its options, which hold the
  keyring when it is supplied with the `keyring` option, and the built-in keyrings never show their keys.

## Options

Set options with `#option`, as for any other stream:

~~~ruby
path = IOStreams.path("people.csv.encrypted")
path.option(:encrypted, keyring: [:default, :archive], context: {"tenant" => "42"})
~~~

| Option | When | Default | Description |
|--------|------|---------|-------------|
| `keyring` | Both | Writing: `:default`. Reading: every registered keyring | The name of a registered keyring, an Array of names, or a keyring itself. `Path#to_h` stores a name as its text, while a keyring itself raises `ArgumentError` there, since it holds a key. |
| `context` | Both | `{}` | Writing: pairs of text that the file holds, authenticated with it, and passed to each keyring. Reading: pairs that the file must hold, or reading raises `Corrupt`. See [Encryption context](#encryption-context). |
| `frame_length` | Writing | 65,536, 64 KiB | The bytes of plaintext in each frame, from 1 to 16 MiB. Every reader of the format reads any frame length. |

A setting that is not valid, such as a keyring name that is not registered, raises `ArgumentError` before the file is
opened, so an existing file is never replaced:

~~~ruby
IOStreams.path("people.csv.encrypted").option(:encrypted, keyring: :archive).write("name,login\n")
# ArgumentError: No keyring is registered as :archive: register one with
#   IOStreams.register_keyring(:archive, keyring). Registered: :default.
~~~

## Naming and rotating keys

### Naming keyrings

A keyring has two names, which change for different reasons:

| Name | Example | Chosen by | Stored | Changes |
|------|---------|-----------|--------|---------|
| The name it is registered as | `:default`, `:archive`, `:partner_acme` | Your application, in each environment | In your application's configuration, and as text by `Path#to_h`, never in a file | Freely: it says which keyring writes for a purpose |
| The identity of its key | Raw AES: namespace `"acme"` and name `"files-2026-12"`. AWS KMS: the key ARN | You, for each key | In every file, beside the wrapped data key | Never: every reader, in any language, finds the key by it |

* **A registered name describes a purpose,** never a key, so code and stored path settings name `:default` or
  `:archive`, and rotating a key changes configuration, not code.
* **A key's identity names one key for good.** Never give new key material an old name: include the date or a
  version, such as `files-2026-12`. A keyring of the right name with the wrong key cannot unwrap the data key, so
  reading raises `MissingKey`.
* **A KMS key keeps its ARN** when AWS rotates its key material, so nothing changes in IOStreams.

### Rotating a raw AES key

Rotating to a new key takes two deploys, since a server that lacks the new key cannot read the files written with it:

1. **Add:** register the new key under a second name, such as `:next`, on every server. Every server can now read
   files wrapped with either key, since reading asks every registered keyring.
2. **Promote:** register the new key as `:default`, and the old one under another name, such as `:previous`. New files
   are now written with the new key.
3. **Move old files, or not:** copying a file to a new `.encrypted` file encrypts it again with the new key. A file
   that is left alone stays readable while its old key is registered.
4. **Retire:** once no file needs the old key, stop registering it, and delete it from the secrets store.

~~~ruby
# Step 1: every server reads files wrapped with either key
old_key = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2025-06", key: ENV.fetch("FILES_KEY_2025_06"))
new_key = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: ENV.fetch("FILES_KEY_2026_12"))
IOStreams.register_keyring(:default, old_key)
IOStreams.register_keyring(:next, new_key)

# Step 2: new files use the new key, and old files still read
IOStreams.register_keyring(:default, new_key)
IOStreams.register_keyring(:previous, old_key)
~~~

Each keyring holds one key, so moving a file to a new key in step 3 is a copy:

~~~ruby
IOStreams.path("archive/people.csv.encrypted").copy_from(IOStreams.path("old/people.csv.encrypted"))
~~~

## Encryption context

The encryption context is a set of pairs of text that a file holds, such as the tenant it belongs to or what it is for.
It is not secret: the header holds it unencrypted, so never put a secret or personal data in it. It is authenticated
with the file, so it cannot be changed without the file failing to read, and it is passed to each keyring, which a raw
AES keyring authenticates with the wrapped data key.

Supply it when writing:

~~~ruby
path = IOStreams.path("exports/tenant-42/people.csv.encrypted")
path.option(:encrypted, context: {"tenant" => "42", "purpose" => "export"})
path.write("name,login\nJack Jones,jjones\n")
~~~

When reading, the `context` option names the pairs that the file must hold. A file that lacks one, or holds another
value for it, raises `IOStreams::Errors::Corrupt`, naming the pair:

~~~ruby
path = IOStreams.path("exports/tenant-42/people.csv.encrypted")
path.option(:encrypted, context: {"tenant" => "7"})
path.read
# IOStreams::Errors::StreamFailure: The encryption context of the encrypted data holds "tenant" => "42",
#   where reading requires "tenant" => "7"
~~~

The pairs are checked before any keyring is asked to unwrap the data key, so a file written for another purpose
costs no request of a key service, and its context is authenticated once the data key is unwrapped.

This binds a file to its purpose: every file encrypted with the same key reads with that key, so without a context
that the reader requires, a file could be swapped for another one encrypted with the same key, such as another
tenant's file, or an older copy of the same file. Requiring the pairs that a file must hold, such as its tenant or
date, rejects a file that was swapped.

Keys that start with `aws-crypto-` are reserved for the AWS Encryption SDK, so writing with one raises
`ArgumentError`. A [signed file](#signed-files) holds its public key under `aws-crypto-public-key`, which the `context`
option can require when reading, as any other pair, so that only the file signed with that key is read.

## Reading a range of a file

`range:` reads a range of the plaintext of an `.encrypted` file, such as 1,000 bytes from the middle of a large file,
decrypting only the frames that hold it, without reading or decrypting the rest of the file. The range is a Ruby Range
of the offsets of the bytes of the plaintext, as for any other file, see
[Reading a range of bytes](streams#reading-a-range-of-bytes):

~~~ruby
path = IOStreams.path("s3://my-bucket/archive.bin.encrypted")

data = path.read(range: 1_000_000...1_001_000)

path.reader(range: 5_000_000..) do |io|
  while (block = io.read(65_536))
    process(block)
  end
end
~~~

It returns the same bytes as reading the whole file and taking the range of them: a range that runs past the end of
the plaintext returns the bytes within it, and one that starts at or after its end returns `""`. It reads:

* the first 4 KiB of the file, or more when its header is longer, and unwraps its data key with the keyrings, as
  reading the whole file does, with the same checks in the same order: the pairs that the `context` option requires,
  see [Encryption context](#encryption-context), and the public key of a [signed file](#signed-files), before any
  keyring is asked, then the key commitment and the tag of the header;
* then only the frames that hold the range, with one request of the store, or with the requests of 8 MiB in which
  S3 and Google Cloud Storage read a range. Each frame is verified with the data key and its frame number, as reading
  the whole file verifies it, so a changed frame, or one moved from elsewhere in the file, raises
  `IOStreams::Errors::Corrupt` before its plaintext is returned.

A range that can reach the end of the file, such as `1_000_000..`, also needs the size of the plaintext, which is found
from the size of the file, since every frame but the last holds the frame length of plaintext. An unsigned file needs
no more requests for it. A signed file ends with a signature, after its final frame, of a length that varies, so the
start of each frame that can be its final frame is read, 24 bytes each, which is one or two more requests for frames
longer than 40 bytes. A range without an end, or that ends past the end of the plaintext, then reads through the
final frame, whose tag proves where the plaintext ends, so that a file cut short raises rather than returning less:
also a range that starts at or after the end, which returns `""` once the final frame verifies. A range that ends at
the end of the plaintext reads only the frames that hold it.

A range proves only the frames that it reads. A file that was cut short or changed after the range is not detected, and
the signature of a signed file, which covers the whole file, is not verified, so a range of a signed file does not show
which key holder wrote it, though each frame that it reads is still authenticated with the data key. Anyone who can read
the file holds that key, even a role that may only decrypt with an AWS KMS key, so a range accepts a frame that they
changed, of a signed file too, see [AWS KMS keyrings](#aws-kms-keyrings). A range that reads the final frame checks that
the file ends right after it, or after the footer of a signed file, as reading the whole file does, and raises
`IOStreams::Errors::Corrupt` for data after it, or for a frame where the size of the file puts the end of the plaintext
that is not the final frame. To check a whole file, read the whole file.

An IO whose size is not known, such as a pipe supplied to `IOStreams.stream`, cannot be read from the middle either, so
its frames are read and verified in turn from the first, as reading the whole file does, and the plaintext before the
range is discarded. A range of it that reads the final frame also reads the footer of a signed file, and raises
`IOStreams::Errors::Corrupt` for data after either, without verifying the signature.

A range is of the bytes that your code reads, so every stream that the file name implies must read a range of its
data, which only `.encrypted` does: a range of `data.csv.gz.encrypted` raises `ArgumentError` before the file is
opened, since gzip would have to read every byte before the range.

## Other languages and the AWS Encryption CLI

`.encrypted` files are compatible with the AWS Encryption SDK: IOStreams reads and writes version 2 of its
[message format](https://github.com/awslabs/aws-encryption-sdk-specification), with framed content, so a file that
IOStreams writes is decrypted by AWS's SDKs for C, .NET, Go, Java, JavaScript, Python and Rust, given a keyring that
unwraps its data key, such as a Raw AES keyring of the same namespace, name and key, or an AWS KMS keyring of the same
key ARN. IOStreams checks this against
AWS's decrypt test vectors, and in both directions against Python's SDK, whose script,
[`test/encrypted_interop.py`](https://github.com/reidmorrison/iostreams/blob/main/test/encrypted_interop.py), is an
example of decrypting and encrypting `.encrypted` files in Python. IOStreams is not one of AWS's SDKs, and AWS does
not endorse it.

IOStreams writes the unsigned algorithm suite `AES_256_GCM_HKDF_SHA512_COMMIT_KEY` (0x0478), which every SDK reads.
It reads both that suite and the signed suite `AES_256_GCM_HKDF_SHA512_COMMIT_KEY_ECDSA_P384` (0x0578), which the SDKs
and the [AWS Encryption CLI](https://docs.aws.amazon.com/encryption-sdk/latest/developer-guide/crypto-cli.html) write
by default, verifying its signature, see [Signed files](#signed-files). The CLI names the files that it encrypts
`.encrypted` by default, so IOStreams reads such a file by its name, with a keyring that unwraps its data key. The
CLI's `--decrypt-unsigned` mode, which accepts only unsigned files, decrypts the files that IOStreams writes.

The SDKs write frames of 4 KiB by default, where IOStreams writes 64 KiB, which encrypts faster. Every reader of the
format reads a file of any frame length.

### Signed files

A file in the signed suite also holds an ECDSA signature, with the curve P-384 and SHA-384, over the whole file. Its
writer made a key pair for that one file, put the public key in the file's encryption context, under the key
`aws-crypto-public-key`, signed the file, and discarded the private key. IOStreams verifies the signature with that
public key, and raises `IOStreams::Errors::Corrupt` when it does not verify, when the footer that holds it, after the
final frame, is missing or cut short, or when the public key is missing or not valid, see [Failures](#failures).

The signature matters only when a wrapping key separates the programs that read files from those that write them, as the
permissions of an AWS KMS key can: the public key is part of the KMS encryption context, so a role that may only
`kms:Decrypt` can read a file, but cannot write one that verifies, though a [range](#reading-a-range-of-a-file) of the
file, which does not verify the signature, accepts a frame that such a role changed, see
[AWS KMS keyrings](#aws-kms-keyrings). Without a signature, anyone who can read a file can also change it, or write one,
so that other readers accept it. With a raw AES or Symmetric Encryption keyring, whoever can unwrap a data key can also
wrap one, so a signature adds nothing.

The signature covers the whole file, so it can be verified only once the whole file has been read. Each frame is still
authenticated by the data key before its plaintext is handed on, so a change to any frame by anyone without the data key
raises before its plaintext is read. A file whose signature does not verify, however, raises only once the plaintext of
every frame but the final one has been handed on to your block, as with [PGP](security#pgp), while the plaintext of the
final frame is handed on only once the signature verifies. To process a signed file only once its signature verifies,
read it once before processing it, or process it within a database transaction.

Verifying the signature hashes the whole file with SHA-384, which takes longer than decrypting it: a signed file reads
at about a third of the speed of an unsigned one on MRI, and about half on JRuby. IOStreams writes only unsigned files.
To have the CLI or an SDK write unsigned files too, choose the unsigned suite: in the CLI with
`--algorithm AES_256_GCM_HKDF_SHA512_COMMIT_KEY`, or in an SDK with its algorithm suite setting.

## Why AES-GCM

AES-GCM is the standard authenticated cipher of current protocols, used by TLS 1.3, SSH, the AWS Encryption SDK, Tink,
Active Record Encryption and Lockbox. It encrypts the data and proves its integrity in one pass, with a 16-byte tag
that any change to the data fails, and runs in hardware on every current server CPU: in frames of 64 KiB, about
6 GiB/s on MRI, and 2 GiB/s on JRuby with the JDK's cipher, so it adds under 1% to writing a file compressed with gzip.

AES-GCM over a whole file would check its one tag only after the last byte, so a reader would have to hold the whole
file, or hand on plaintext that it had not checked yet. So the format adds:

* **Frames:** each 64 KiB of plaintext is sealed on its own, with its own tag, and a reader hands on a frame's
  plaintext only once its tag verifies.
* **Frame numbers, and a final frame:** each frame's number is bound into it, and the last one is marked as the final
  frame, which is written only when the write finishes, so a frame that was moved, removed or repeated, or a file cut
  short, fails to read.
* **A new data key for every file,** so that AES-GCM's limits on the data and the number of IVs for one key never
  apply: a 1 TiB file is 16 million frames, far below the 4 billion that the format allows.
* **Key commitment:** the header commits to the data key, so that a file decrypts to only one plaintext, whatever the
  key that a reader holds.

## What it protects, and what it does not

| Protects | Does not protect |
|----------|------------------|
| A file's contents at rest and in transit, from anyone without a key that unwraps its data key | The file's name, its size to within a frame, and its timestamps |
| Detects a changed, missing, reordered or truncated frame, and a wrong key | Which key holder wrote a file, since IOStreams writes files that are not signed: anyone who can read one can also change it or write one, even a role that may only decrypt with an AWS KMS key, see [AWS KMS keyrings](#aws-kms-keyrings) and [Signed files](#signed-files) |
| One plaintext per file, by key commitment | Plaintext in memory, in the temp files of zip, xlsx and Parquet, or wherever your application puts it |
| | A file swapped for another one under the same key, unless the encryption context binds it, such as a tenant or date pair that the reader requires, see [Encryption context](#encryption-context) |

A Symmetric Encryption keyring wraps data keys with the gem's cipher, which also encrypts your application's own
values, so its files may also be written by someone who holds none of its keys, but can obtain the gem's ciphertexts of
data of their choosing, see [Symmetric Encryption keyrings](#symmetric-encryption-keyrings).

AES-256 holds up against a quantum computer, which roughly halves the strength of a symmetric key, leaving about 128
bits. A raw AES keyring never sends a key anywhere, so how a file travels to its store does not matter once it is
encrypted. The ECDSA P-384 signature of a [signed file](#signed-files) does not hold up: a quantum computer could forge
it, so it is no lasting proof of who wrote a file, while the file's encryption is unaffected.

An AWS KMS keyring is only as safe from a quantum computer as Ruby's TLS, since the data key crosses TLS in clear: the
keyring sends it to KMS to encrypt it, and KMS returns it to decrypt it. Traffic recorded now could be decrypted later,
unless the connection agreed on its keys with a post-quantum key exchange. MRI does, with the hybrid X25519MLKEM768,
when Ruby's OpenSSL is version 3.5 or later, since KMS supports it, while a Ruby built with an older OpenSSL, and JRuby
on Java 21 or 25, use a classical key exchange. Java 27 adds the hybrid. See
[Post-quantum readiness](security#post-quantum-readiness).

## Failures

Reading a file that cannot be read raises `IOStreams::Errors::StreamFailure`, tagged with the kind of failure, see
[Errors](errors#what-each-stream-raises):

* **`IOStreams::Errors::MissingKey`:** no keyring unwraps any of the file's data keys. The message names the key of each
  one, so that you can register a keyring of one of them:

  ~~~
  IOStreams::Errors::StreamFailure: No keyring unwraps a data key of the encrypted data, which is wrapped with the raw
  AES key "files-2026-12" of namespace "acme": register a keyring of that key, see IOStreams.register_keyring. A
  keyring of the same name with other key material, or a wrapped data key that was changed, does not unwrap it either
  ~~~

  A keyring of the right name with other key material does not unwrap it either, nor does a keyring whose wrapped data
  key in the file, or the file's encryption context, was changed, since a changed wrapped key cannot be told apart
  from the wrong key. A change anywhere else in the file raises `Corrupt`, as does a changed encryption context that
  no longer holds a pair that the `context` option requires.

  When a keyring raises a failure of its own, tagged with its kind, such as `IOStreams::Errors::Unavailable` for a key
  service that cannot be reached, reading still asks the other keyrings, and raises that failure, rather than
  `MissingKey`, only when none of them unwraps a data key, preferring an `Unavailable` failure, since reading again
  later can succeed.

* **`IOStreams::Errors::Unavailable`:** AWS KMS could not be reached, or could not handle a request of an
  [AWS KMS keyring](#aws-kms-keyrings) at the time, such as when it throttles requests, so that reading or writing the
  file again later can succeed. It tags the exception of the AWS SDK, such as
  `Aws::KMS::Errors::ThrottlingException`, as `MissingKey` tags it for a request that KMS refuses, such as for a key
  that the credentials may not use.

* **`IOStreams::Errors::Corrupt`:** the file was changed, damaged or cut short, or more data follows its final frame,
  or the footer of a signed file, or it is not an `.encrypted` file at all, or its encryption context lacks a pair that
  the `context` option requires. So does a [signed file](#signed-files) whose signature does not verify, whose
  footer is missing or cut short, or whose encryption context lacks a valid public key, and a file that is not signed
  but whose context holds a public key. So does a file in a part of the format that IOStreams does not read: version 1
  of the format, content that is not framed, a frame length over 16 MiB, or more than 16 wrapped data keys, which
  IOStreams refuses so that a hostile header cannot make it allocate gigabytes.

Each frame is checked before its plaintext is handed on, so a damaged frame raises before any of its plaintext is
read, while the frames before it have been read already, as with any other stream. The signature of a signed file is
checked once the whole file has been read, before the plaintext of its final frame is handed on. To process a file
only when the whole of it reads, read it once before processing it, or process it within a database transaction.
A range of a file raises these failures for what it reads: the header, the data key and the frames that hold the
range, but not the signature, see [Reading a range of a file](#reading-a-range-of-a-file).

Writing never leaves a file that a reader accepts unless the write finished: an exception raised within the block
discards the file, and data written to an IO that you supply lacks its final frame, so reading it raises `Corrupt`.

A setting that is not valid raises `ArgumentError`. When writing, it raises before the file is opened: a keyring name
that is not registered, such as `:default` before any keyring is registered, a context that is not pairs of text or
holds a reserved key, or a frame length out of range. When reading, it raises before any data is read: a keyring name
that is not registered, no keyring registered at all, or a context that is not pairs of text.

## Moving from `.enc` {#moving-from-enc}

`.enc` files, which the symmetric-encryption gem encrypts, keep working as they are, so files encrypted years ago stay
readable: `.enc` itself is not deprecated. From version 5 the gem reads and writes `.enc` files itself, and IOStreams
hands them to it, while reading and writing them with symmetric-encryption 4 is deprecated, see
[Upgrading to v3.1](upgrading#symmetric-encryption-4-deprecated). New files can be written as `.encrypted` instead,
whose frames are authenticated with AES-256-GCM, and which other languages read with the right keyring. Either way of
moving works:

1. **Keep your Symmetric Encryption keys:** register a Symmetric Encryption keyring, which wraps each file's data key
   with the gem's primary cipher, so no new secret is needed:

   ~~~ruby
   IOStreams.register_keyring(:default, IOStreams.keyring(:symmetric_encryption))
   ~~~

   Only Ruby with the same Symmetric Encryption configuration reads these files, unless a second keyring, such as a
   raw AES keyring, wraps each one too, see [Symmetric Encryption keyrings](#symmetric-encryption-keyrings).

2. **New keys:** register a raw AES keyring of a key from `IOStreams.generate_key`, as in the
   [Quick start](#quick-start), for files that every AWS Encryption SDK reads.

Then name the files that your application writes `.encrypted`, such as `export.csv.encrypted` where it wrote
`export.csv.enc`. Existing `.enc` files are still read by their names. To convert one, copy it to an `.encrypted`
path, which decrypts it and encrypts it again:

~~~ruby
IOStreams.path("archive/2025/export.csv.encrypted").copy_from("archive/2025/export.csv.enc")
~~~

An `.enc` file is compressed by default, and an `.encrypted` file is not, so to compress the copy as well, name it
`.gz.encrypted`, such as `archive/2025/export.csv.gz.encrypted`.
