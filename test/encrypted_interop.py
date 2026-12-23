"""The Python side of `rake encrypted_interop`, which test/encrypted_interop.rb runs.

Python's aws-encryption-sdk (Apache License 2.0), with a raw AES key and no AWS account:

  encrypt <dir>  writes a message of each suite, and of the SDK's default suite, which signs, for each size in the
                 sizes of <dir>/settings.json, that IOStreams then reads.
  decrypt <dir>  decrypts each message that IOStreams wrote, listed in <dir>/written.json, and checks that a message
                 cut short and one with a flipped bit raise. Exits with 1 when a check fails.
"""

import base64
import json
import logging
import os
import sys

import aws_encryption_sdk
from aws_encryption_sdk import CommitmentPolicy
from aws_encryption_sdk.identifiers import Algorithm, EncryptionKeyType, WrappingAlgorithm
from aws_encryption_sdk.key_providers.raw import RawMasterKeyProvider, WrappingKey

# The SDK logs the traceback of a message that raised, for each damaged message, as well as raising.
logging.getLogger("aws_encryption_sdk").setLevel(logging.CRITICAL + 1)

SUITES = {
    "unsigned": Algorithm.AES_256_GCM_HKDF_SHA512_COMMIT_KEY,
    "signed": Algorithm.AES_256_GCM_HKDF_SHA512_COMMIT_KEY_ECDSA_P384,
    # Written without an algorithm, in the suite that the SDK chooses by default.
    "default": None,
}


def sample(size):
    """The same bytes as EncryptedInterop.sample in Ruby."""
    return bytes((i * 7 + 3) % 256 for i in range(size))


def provider(settings):
    """A raw master key provider of the raw AES key in the settings, which a raw AES keyring reads and writes."""
    key = base64.b64decode(settings["key"])

    class Provider(RawMasterKeyProvider):
        provider_id = settings["namespace"]

        def _get_raw_key(self, key_id):
            return WrappingKey(
                wrapping_algorithm=WrappingAlgorithm.AES_256_GCM_IV12_TAG16_NO_PADDING,
                wrapping_key=key,
                wrapping_key_type=EncryptionKeyType.SYMMETRIC,
            )

    keys = Provider()
    keys.add_master_key(settings["name"].encode("utf-8"))
    return keys


def encrypt(directory, settings, client, keys):
    for suite, algorithm in SUITES.items():
        options = {} if algorithm is None else {"algorithm": algorithm}
        for size in settings["sizes"]:
            message, _header = client.encrypt(
                source=sample(size),
                key_provider=keys,
                encryption_context=settings["context"],
                frame_length=settings["frame_length"],
                **options,
            )
            with open(os.path.join(directory, f"py_{suite}_{size}.encrypted"), "wb") as file:
                file.write(message)
    print(f"python wrote {len(SUITES) * len(settings['sizes'])} messages")


def decrypt(directory, settings, client, keys):
    with open(os.path.join(directory, "written.json")) as file:
        written = json.load(file)
    failures = 0
    for entry in written["messages"]:
        with open(os.path.join(directory, entry["file"]), "rb") as file:
            message = file.read()
        try:
            plaintext, header = client.decrypt(source=message, key_provider=keys)
            context = header.encryption_context
            problems = []
            if plaintext != sample(entry["size"]):
                problems.append("other plaintext")
            if any(context.get(key) != value for key, value in settings["context"].items()):
                problems.append(f"encryption context {context}")
            if header.algorithm != SUITES["unsigned"]:
                problems.append(f"suite {header.algorithm.name}")
            if header.frame_length != entry["frame_length"]:
                problems.append(f"frame length {header.frame_length}")
        except Exception as error:
            problems = [f"{type(error).__name__}: {error}"]
        failures += report(f"python read {entry['file']}", problems)

    for name, damage in written["damaged"].items():
        with open(os.path.join(directory, name), "rb") as file:
            message = file.read()
        try:
            client.decrypt(source=message, key_provider=keys)
            failures += report(f"python {damage}", ["decrypted"])
        except Exception as error:
            print(f"python {damage}: raised {type(error).__name__}")
    return failures


def report(label, problems):
    print(f"{label}: {'ok' if not problems else ', '.join(problems)}")
    return 1 if problems else 0


def main():
    command, directory = sys.argv[1], sys.argv[2]
    with open(os.path.join(directory, "settings.json")) as file:
        settings = json.load(file)
    client = aws_encryption_sdk.EncryptionSDKClient(commitment_policy=CommitmentPolicy.REQUIRE_ENCRYPT_REQUIRE_DECRYPT)
    keys = provider(settings)
    if command == "encrypt":
        encrypt(directory, settings, client, keys)
    elif decrypt(directory, settings, client, keys) > 0:
        sys.exit(1)


main()
