# frozen_string_literal: true

require "openssl"

module IOStreams
  module Encrypted
    class Signature
      # ECDSA with P-384 and SHA-384 through Ruby's openssl, which `IOStreams::Encrypted::Signature` uses on MRI. It
      # hashes the message with SHA-384 as it is read, and verifies the signature over the hash.
      class Openssl
        # The name of the curve P-384 in OpenSSL.
        CURVE = "secp384r1"

        # The name of the hash in OpenSSL.
        DIGEST = "SHA384"

        # Returns [IOStreams::Encrypted::Signature::Openssl] a new verifier of the public key of the supplied compressed
        # point, or nil when it is not a point of the curve, which OpenSSL decompresses.
        def self.verifier(point)
          return if point.nil?

          group = ::OpenSSL::PKey::EC::Group.new(CURVE)
          point = ::OpenSSL::PKey::EC::Point.new(group, point)
          new(::OpenSSL::PKey::EC.new(public_key_info(point.to_octet_string(:uncompressed))))
        rescue ::OpenSSL::PKey::EC::Point::Error, ::OpenSSL::PKey::PKeyError
          nil
        end

        # Returns [String] the DER of the SubjectPublicKeyInfo of the supplied uncompressed point of the curve, from
        # which OpenSSL 3 builds a public key, which it cannot change once built.
        def self.public_key_info(point)
          algorithm = ::OpenSSL::ASN1::Sequence.new(
            [::OpenSSL::ASN1::ObjectId.new("id-ecPublicKey"), ::OpenSSL::ASN1::ObjectId.new(CURVE)]
          )
          ::OpenSSL::ASN1::Sequence.new([algorithm, ::OpenSSL::ASN1::BitString.new(point)]).to_der
        end
        private_class_method :public_key_info

        private_class_method :new

        def initialize(key)
          @key    = key
          @digest = ::OpenSSL::Digest.new(DIGEST)
        end

        # Hashes the supplied bytes of the message.
        def update(data)
          @digest.update(data)
        end

        # Returns [true|false] whether the supplied DER of a signature verifies over the hash of the bytes hashed.
        def verify?(signature)
          @key.verify_raw(nil, signature, @digest.digest)
        rescue ::OpenSSL::PKey::PKeyError
          false
        end
      end
    end
  end
end
