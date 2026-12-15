# frozen_string_literal: true

# A message of AWS's decrypt test vectors of the AWS Encryption SDK, which its Python SDK 2.3.0 wrote:
# https://github.com/awslabs/aws-encryption-sdk-test-vectors, by Amazon.com, Inc. or its affiliates, under the Apache
# License 2.0, vector 0ad09b52-f6d2-429a-b50d-6c0147033cff of vectors/awses-decrypt/python-2.3.0.zip at commit
# b6a6c91e62cc67f891b5dc3d11b0f047d10baf76, see test/encrypted_vectors.rb: its header, of suite 0x0478 with frames of
# 512 bytes, its data key, which the 256-bit raw AES key "aes-256" of the vectors unwraps, and the key of its frames,
# with which its header's tag verifies.
module AwsVector
  # The header, with its tag.
  HEADER = %w[
    020478b98e3991c662364f023e80f8e944988d2a5e1561ac28afdc2251d6d6cf981f050044000200046b657931000476616c310016756e6963
    6f64655f6b65795fd0bbd0bed0b2d0b8d0b5001c756e69636f64655f76616c75655fd09fd180d0b5d0b4d0b8d181d0bb0001001a6177732d72
    61772d766563746f72732d70657273697374616e74001b6165732d323536000000800000000cd8541cb13640b91ffe3c9f3f003094435b5cde
    6e4bf9a73ef25186c23fecb78c4cbe85793c28bcc043ed73e483c2ee257e986e734bf759fd41a14080ec220200000200433d7c50e9c4476e19
    3b02a4d228ecfec3ebe3f376c66aedf205f6374f1d4caf988db987475284e71b21b38b66efd36e
  ].join.then { |hex| [hex].pack("H*") }.freeze

  # The message ID in the header.
  MESSAGE_ID = ["b98e3991c662364f023e80f8e944988d2a5e1561ac28afdc2251d6d6cf981f05"].pack("H*").freeze

  # The encryption context in the header.
  CONTEXT = {"key1" => "val1", "unicode_key_ловие" => "unicode_value_Предисл"}.freeze

  # The serialized encryption context in the header.
  SERIALIZED_CONTEXT = %w[
    000200046b657931000476616c310016756e69636f64655f6b65795fd0bbd0bed0b2d0b8d0b5001c756e69636f64655f76616c75655fd09f
    d180d0b5d0b4d0b8d181d0bb
  ].join.then { |hex| [hex].pack("H*") }.freeze

  # The data key.
  DATA_KEY = ["5cd3b8d1187b7c8dbb29074e395fdd3bd87d7fb6a82624e78f5a7a03942c85b7"].pack("H*").freeze

  # The commitment to the data key in the header.
  COMMITMENT = ["433d7c50e9c4476e193b02a4d228ecfec3ebe3f376c66aedf205f6374f1d4caf"].pack("H*").freeze

  # The key of the frames, which the suite derives from the data key, and with which the header's tag verifies.
  FRAME_KEY = ["e451b78ac34b539f43a07e627b30b12c7a30f5720a835b2151e45e36cbf054b5"].pack("H*").freeze
end
