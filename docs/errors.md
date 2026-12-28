---
layout: default
title: Errors
description: >-
  Rescue a missing file, a file that cannot be accessed, a server that cannot
  be reached, or a file whose data is corrupt, the same way wherever the file is
  stored and however it is compressed or encrypted, keeping the exception that
  was raised, and the other exceptions that IOStreams raises.
---

**Contents**

* TOC
{:toc}

When a path's storage fails, for example because the file does not exist, the path raises the exception that its
storage raised, such as `Errno::ENOENT` for a local file or `Aws::S3::Errors::NoSuchKey` for S3. It tags that
exception with the kind of failure: `IOStreams::Errors::NotFound`, `PermissionDenied` or `Unavailable`.

Likewise, when a stream cannot read the data of a file, for example because a file named `.gz` is not gzip data, or a
zip file does not contain the file to read, the stream raises the exception of its gem, such as
`Zlib::GzipFile::Error`, tagged with the kind of failure: `IOStreams::Errors::Corrupt`, `MissingEntry` or
`MissingKey`.

Rescue the kind of failure, rather than the exception from one storage or one gem, so that the same code keeps working
when the path changes, for example from a local file in development to S3 in production, or from `.gz` to `.zip`. See
[Paths are configuration](config#paths-are-configuration). It also keeps working when IOStreams replaces the gem that
reads a stream with a newer or better one, or reads it with another library on another platform, as JRuby reads zip
files with Java.

## Rescue the kind of failure

~~~ruby
path = IOStreams.path(ENV.fetch("IMPORT_PATH"))

begin
  path.each(:hash) do |record|
    Order.import(record)
  end
rescue IOStreams::Errors::NotFound => e
  logger.info("Nothing to import yet: #{e.display_name}")
end
~~~

The same rescue handles the missing file whether `IMPORT_PATH` is `~/imports/orders.csv`,
`sftp://sftp.example.org/~/orders.csv`, `s3://my-bucket/imports/orders.csv` or
`https://example.org/orders.csv`.

Rescuing the exception of one storage only works for that storage:

~~~ruby
# Avoid: misses a file that does not exist on S3, SFTP or HTTP.
rescue Errno::ENOENT

# Avoid: has to know every storage, and also rescues SFTP and HTTP failures that are not a missing file.
rescue Errno::ENOENT, Aws::S3::Errors::NoSuchKey, IOStreams::Errors::CommunicationsFailure
~~~

## Rescue a file that cannot be read, whatever its streams

~~~ruby
path = IOStreams.path(ENV.fetch("IMPORT_PATH"))

begin
  path.each(:hash) do |record|
    Order.import(record)
  end
rescue IOStreams::Errors::Corrupt => e
  logger.error("#{path.display_name} cannot be read, ask for it to be sent again", e)
end
~~~

The same rescue handles a file that is damaged, cut short, or not what its file name says at all, whether `IMPORT_PATH` is
`orders.csv.gz`, `orders.csv.bz2`, `orders.csv.zst`, `orders.zip`, `orders.csv.encrypted`, `orders.csv.enc`,
`orders.csv.pgp` or `orders.xlsx`.

Rescuing the exception of one gem only works for that stream:

~~~ruby
# Avoid: misses a corrupt file once the file name changes to .bz2 or .zip.
rescue Zlib::GzipFile::Error
~~~

A key that is missing, or a passphrase that is wrong, is a problem of the configuration rather than of the file, so it
raises `IOStreams::Errors::MissingKey` instead, which sending the file again will not fix:

~~~ruby
begin
  path.each(:hash) do |record|
    Order.import(record)
  end
rescue IOStreams::Errors::MissingKey => e
  raise(ConfigurationError, "Check the PGP keys and passphrase for #{e.display_name || path.display_name}")
end
~~~

## Rescue a row that cannot be read

A row of a file that cannot be read raises an exception that includes `IOStreams::Errors::RowError`, which names the
record that it is in, counting from 1 without the header row, and the line of the file that the record starts on,
whichever format the file is in:

~~~ruby
begin
  IOStreams.path(ENV.fetch("IMPORT_PATH")).each(:hash) do |record|
    Order.import(record)
  end
rescue IOStreams::Errors::RowError => e
  logger.error("Fix the file and send it again: #{e.message}")
  # => Fix the file and send it again: Illegal quoting, in record 3 on line 5
end
~~~

`#record_number` and `#line_number` hold them, also for the rows of a [slice](background_jobs), which keep those of their
file, and for `validate: true`, which checks every row of a file before it is sliced, and `#reason` the message
without them, for code that compares the whole message. A header row names its line only, since it is not a record.
The line is `nil` for a source without lines, such as a Parquet file or a query. To name them for a failure of your
own code, read the rows with `each_with_numbers`, see [Row and record numbers](streams#row-and-record-numbers).

It is raised for:

* A value that is not valid for its field, `IOStreams::Errors::InvalidValue`, see
  [Values that are not valid](streams#values-that-are-not-valid).
* A row whose values do not fit the columns, `IOStreams::Errors::InvalidHeader`, such as a row with a value after
  the last column, or a JSON record with a key that the schema does not have.
* A fixed width line of another length, `IOStreams::Errors::InvalidLineLength`.
* A JSON line that is not an object, `IOStreams::Errors::TypeMismatch`.
* A line that is not a row of its format, such as CSV whose quoting is not valid, or JSON that is not valid, for which
  the format raises the exception of the gem that reads it, `CSV::MalformedCSVError` or `JSON::ParserError`, tagged
  with `IOStreams::Errors::RowError`.
* CSV text written to a spreadsheet, such as with `writer(:line)` or a copy of a CSV file, whose quoting is not
  valid, as the csv gem's `CSV::MalformedCSVError` tagged with `IOStreams::Errors::RowError`, naming the line of the
  text that the record starts on, such as `Illegal quoting, on line 2`, since only the code that writes the text knows
  whether it starts with a header row.

`on_invalid:` takes only the rows whose values are not valid, so the others still stop the read, since no value of a
field explains them.

The exception of a gem is kept, as for the failure of a stream, so that it can still be rescued by its class, and its
message ends with the record and line of the file, rather than the line within the text of the row that the gem names,
since each row is read on its own: `Illegal quoting, in record 3 on line 5`, where the csv gem raised `Illegal quoting
in line 1.`, and `unexpected end of input at column 9, in record 3 on line 5`, where the json gem raised `unexpected end
of input at line 1 column 9`, keeping the column within the line. `#line_number` is the line of the file; `#lineno`
keeps the csv gem's line within the row. Rescue `IOStreams::Errors::RowError` rather than the exception of a gem, so
that the code works whichever format the file is in.

## The exception tree

The kinds of failure are modules that tag the exception that the storage, or the gem of a stream, raised:

* `IOStreams::Errors::StorageError`: the storage of a path, or the database of a query, failed, see
  [What a query raises](#what-a-query-raises), or AWS KMS, for an AWS KMS keyring of an `.encrypted` file, could not
  be reached. Every kind of failure of the storage includes it.
  * `IOStreams::Errors::NotFound`: the file, a directory that it is in, or its S3 bucket, does not exist.
  * `IOStreams::Errors::PermissionDenied`: the storage does not permit the access, or the credentials for it are
    missing or not valid.
  * `IOStreams::Errors::Unavailable`: the storage could not be reached, or could not handle the request at the time,
    so that the same request can succeed when it is made again later. So does AWS KMS, for an AWS KMS keyring of an
    `.encrypted` file, see [AWS KMS keyrings](encryption#aws-kms-keyrings).
* `IOStreams::Errors::StreamError`: a stream, such as gzip or zip, cannot read the data of the file. Every kind of
  failure of a stream includes it.
  * `IOStreams::Errors::Corrupt`: the data is not valid in the format of its stream: it is damaged, cut short, or
    not in that format at all, such as a text file named `.gz`, or it uses a part of the format that the stream does
    not support, such as a zip file encrypted with a password.
  * `IOStreams::Errors::MissingEntry`: the file does not contain the entry to read, such as a zip file without the
    file named by `entry_file_name`, or without any file at all.
  * `IOStreams::Errors::MissingKey`: a key that reading the data needs is missing, or cannot be used: the secret key
    that decrypts a PGP file is not in the keyring, or its passphrase is missing or wrong, the public key that checks
    its signature is not in the keyring, no registered keyring unwraps a data key of an `.encrypted` file, or the
    cipher of the version that encrypted an `.enc` file is not configured, or, with symmetric-encryption 5, no cipher
    is. Also when reading or writing an `.encrypted` file with a key of AWS KMS that the credentials may not use, or
    that is disabled or does not exist.

A failure of the storage is never a failure of a stream, so rescuing `NotFound` does not rescue a zip file without
the file to read, which reading again will not fix.

`IOStreams::Errors::RowError` is included by the exceptions of a row of a file that cannot be read, and tags the
exception of the gem that reads a format for one, `CSV::MalformedCSVError` or `JSON::ParserError`, see
[Rescue a row that cannot be read](#rescue-a-row-that-cannot-be-read). Its `#record_number` and `#line_number` name the
row. A row that cannot be read is never a failure of a stream or of the storage.

IOStreams raises these classes itself:

* `IOStreams::Errors::Error`, a `StandardError`:
  * `IOStreams::Errors::AccessDenied`: the path is not within the allowed paths, see
    [Allowed paths](security#allowed-paths), or SFTP `#delete_all` left an entry that the server listed by a name that
    is not the name of a file within its directory, such as `../a.csv`, see [Listing files](path#listing-files). It is
    not a `PermissionDenied`, see below.
  * `IOStreams::Errors::CommunicationsFailure`: an SFTP or HTTP request failed. It is also tagged with the kind
    of failure when the failure is known, such as a `404 Not Found` response.
  * `IOStreams::Errors::StreamFailure`: a stream found that it cannot read the data, such as a zip file that does not
    contain the file to read, or a compressed file within a zip file that is smaller than the zip file
    records. It is tagged with the kind of failure, `Corrupt` or `MissingEntry`.
  * `IOStreams::Errors::MissingHeader`: the columns are needed, but are not known: to write a header row when they
    are not set, or, with a schema, to read a row of a file with a header row before the header row is read.
  * `IOStreams::Errors::InvalidHeader`: the columns of a file do not match its [schema](schemas#fieldsmatch) or
    [contract](contracts): when reading, a header row, or the keys of a JSON record, has columns that `fieldsMatch`
    does not allow, or is missing a required field, or a row has values after its last column that the schema does not
    skip, and when writing, the keys of a record, or the columns or values of a row, that the schema does not skip.
    For a row that is read, it names the record and line, see [RowError](#rescue-a-row-that-cannot-be-read).
    `#contract_errors` lists the problems of the columns before any row is read, see
    [Checking a source](contracts#checking-a-source-before-the-work-starts). Without a schema, it is also raised for
    a header row of two columns that are the same key of a record, such as `a,a,b`, when its records are read, see
    [Records and rows without a schema](formats#records-and-rows-without-a-schema).
  * `IOStreams::Errors::IncompatibleType`: a column whose type its source declares, such as a Parquet file, a query or
    the schema of a file, can never be the type of its field in a [contract](contracts), such as a boolean for a
    number. It is raised when the stream opens, before the first row, and is not an `InvalidHeader`, so that code that
    rescues `InvalidHeader` for missing columns does not rescue it.
  * `IOStreams::Errors::TypeMismatch`: a row or record cannot be converted to the format, such as, with a schema, a
    row written that is neither a Hash nor an Array, or a JSON line that is not an object, which names its record and
    line, see [RowError](#rescue-a-row-that-cannot-be-read).
  * `IOStreams::Errors::DelimiterNotFound`: no line delimiter was found within the maximum line length.
  * `IOStreams::Errors::InvalidValue`: a value is not of the type of its field in the schema or contract, or a field
    that is required has no value, see [Types](schemas#types), also for a record of a contract made with `Order.new`,
    or a time of day that a query reads is outside a day, or an interval that it reads is infinite, see
    [Times of day](queries#times-of-day), which name the column. A value that a reader of rows or records converts
    names the record that it is in and the line that the record starts on, such as `..., in record 6 on line 7`, which
    its `#record_number` and `#line_number` hold, as for every `IOStreams::Errors::RowError`, with its `#field`,
    `#value` and `#reason`, see
    [Values that are not valid](streams#values-that-are-not-valid). `on_invalid:` hands each bad row to a handler
    instead, as an `IOStreams::InvalidRow`. A value that does not follow a [constraint](schemas#constraints) raises
    it too, and so does a value of a field or key that must be [unique](schemas#unique-values) that an earlier record
    of the same read or write had, whose `#field` is the name of the field, or the names of the fields of a key.
  * `IOStreams::Errors::UniqueLimitExceeded`: a read or write has seen more distinct values of a field or key that
    must be [unique](schemas#unique-values) than it remembers, the `uniqueLimit` of the schema, 1,000,000 by default,
    so that it can no longer tell whether a value is a duplicate. It is not an `InvalidValue`, since the value may well
    be unique, so `on_invalid:` does not take it: raise `uniqueLimit`, or check the uniqueness elsewhere, such as with a
    unique index of a database.
  * `IOStreams::Errors::InvalidLineLength`: a fixed width line does not have the length of its schema, which names
    its record and line, see [RowError](#rescue-a-row-that-cannot-be-read).
  * `IOStreams::Errors::ValueTooLong`: a value does not fit within its fixed width field.
  * `IOStreams::Errors::InvalidLayout`: nothing raises it since v3.0 removed the layout of a fixed width file, which a
    schema replaces, see [Upgrading](upgrading#format_options-is-replaced-by-schema). It is kept so that code that
    rescues it still works.
* `IOStreams::Errors::MalformedDataError`, a `RuntimeError`: a quoted value is not closed, by the end of the data
  or within 10 blocks of lines, 640KB by default, see [Lines](streams#lines). Its `#line_number` is the line that the
  value starts on.
* `IOStreams::Errors::InvalidEncoding`, an `Encoding::UndefinedConversionError`: the data is not valid in the
  encoding that it is read or written in, such as UTF-8. Its `#byte_offset` is the offset of the first invalid byte
  within the data after any decompression or decryption, and its `#line_number` is the line that it is on, when it
  is read a line at a time, such as with `each(:line)` or `each(:hash)`, where the lines before it are read first.
  Lines written to a store of slices with `writer(:line)` raise it at the byte offset and on the line that reading
  them from a file would, also for a character that UTF-8 does not have, see [Slices](background_jobs#writing-to-a-store-of-slices).
  The JSON format checks the text of each key and value that it writes, before its line is written, so it raises it
  at the byte offset within that key or value, without a line, such as
  `In a key or value written to JSON, "\xE9" is not valid UTF-8 at byte offset 3`. A spreadsheet converts each value
  of a cell, and each String of CSV text written to it in an encoding other than UTF-8 or binary, such as Windows-1252,
  so it raises it at the byte offset within that value or String, without a line, such as
  `In a String of CSV text written to a spreadsheet, "\x81" in WINDOWS-1252 has no UTF-8 character at byte offset 2`,
  while CSV text in UTF-8 or binary that is not valid UTF-8 raises the error of the CSV parser, tagged as a
  `RowError` on its line, as reading CSV does.
  For example `"\xE9" is not valid UTF-8 at byte offset 1043 on line 12`. As an `Encoding::UndefinedConversionError`,
  its `#error_char` is the invalid bytes, and its `#source_encoding` and `#destination_encoding` the encodings that
  they were read and checked as.
* `IOStreams::Pgp::Failure`, a `StandardError`: gpg failed, for example to decrypt a file or to check its signature,
  or could not be run. When gpg reports why it could not read a file, it is tagged with the kind of failure, see
  [What each stream raises](#what-each-stream-raises).

## What each storage raises

The exception that each storage raises, which is tagged with the kind of failure:

| Kind of failure | Local file | S3 | SFTP | HTTP |
|-----------------|------------|----|------|------|
| `NotFound` | `Errno::ENOENT`, or `Errno::ENOTDIR` below a file | `Aws::S3::Errors::NoSuchKey`, `NoSuchBucket`, `NoSuchVersion`, or `NotFound` from a HEAD request | `IOStreams::Errors::CommunicationsFailure` when reading or writing, or `Net::SFTP::StatusException` | `IOStreams::Errors::CommunicationsFailure` for `404 Not Found` or `410 Gone` |
| `PermissionDenied` | `Errno::EACCES` or `Errno::EPERM` | `Aws::S3::Errors::AccessDenied`, `InvalidAccessKeyId`, `SignatureDoesNotMatch`, `ExpiredToken` and the like, `Forbidden` from a HEAD request, or `Aws::Errors::MissingCredentialsError` | `IOStreams::Errors::CommunicationsFailure` when reading or writing, `Net::SFTP::StatusException`, or `Net::SSH::AuthenticationFailed` | `IOStreams::Errors::CommunicationsFailure` for `401 Unauthorized`, `403 Forbidden` or `407 Proxy Authentication Required` |
| `Unavailable` | Never | `Seahorse::Client::NetworkingError` when S3 cannot be reached, or `Aws::S3::Errors::SlowDown`, `InternalError`, `ServiceUnavailable`, `RequestTimeout`, or a `429`, `500`, `502`, `503` or `504` response, once the AWS SDK has retried the request | `IOStreams::Errors::CommunicationsFailure` when reading or writing, a connection error such as `Errno::ECONNREFUSED` or `SocketError`, or `Net::SSH::Disconnect` | A connection error such as `Errno::ECONNREFUSED`, `SocketError` or `Net::ReadTimeout`, or `IOStreams::Errors::CommunicationsFailure` for `408`, `429`, `500`, `502`, `503` or `504` |

A Google Cloud Storage path makes its requests with the AWS SDK, so it raises the exceptions of the S3 column, and
also tags `Aws::S3::Errors::AuthenticationRequired`, `InvalidAuthentication` and `InvalidSecurity`, which Cloud Storage
raises for credentials that are missing or not valid, as `PermissionDenied`.

A host name that does not resolve, such as a mistyped host, is not `Unavailable`, see [Notes](#notes).

SFTP reads and writes files with the `sftp` program, and uses the `net-sftp` gem for everything else, such as
`#each_child`, `#exist?` and `#delete`.

A failure that is none of these kinds raises its exception without a tag, such as an SFTP host key that does not
match, or an HTTPS certificate that is not trusted.

## What a query raises

Reading the rows of an Active Record query, such as with `IOStreams.stream(relation)` or
`path.copy_from(relation, mode: :hash)`, tags the exception that its database raised in the same way, so that an export
can be retried on `Unavailable`, whether it reads a query or a file:

| Kind of failure | Any database, through Active Record | PostgreSQL | MySQL | SQLite |
|-----------------|-------------------------------------|------------|-------|--------|
| `NotFound` | Never | Never | Never | Never |
| `PermissionDenied` | `ActiveRecord::DatabaseConnectionError` for a user name or password that the database rejects, when its driver does not say otherwise | `PG::InsufficientPrivilege`, for a table or column that the user may not read, or `PG::ConnectionBad` for credentials that the server does not accept, by any method of authentication, such as a password, a client certificate, peer, PAM or LDAP, a role that may not log in, or connect to the database, or a host that `pg_hba.conf` rejects | `Mysql2::Error` of mysql2, or `Trilogy::Error` of trilogy, for an access that MySQL denies, such as error 1045 for a password that it rejects, 1044 for a database that the user may not use, 1142 for a table that the user may not read, or 1370 for a function that the user may not run, or for an account that it does not let connect, such as 3118 for one that is locked, 1862 for one whose password has expired, or 1130 for a client host that no account allows | `SQLite3::PermissionException` or `SQLite3::AuthorizationException` |
| `Unavailable` | `ActiveRecord::ConnectionNotEstablished`, such as `ConnectionTimeoutError` when no connection is free in the pool, when its driver does not say otherwise, though a pool whose every connection the caller holds raises `ArgumentError` at once, untagged, since none can ever be free, `ActiveRecord::QueryAborted`, such as `QueryCanceled`, `StatementTimeout`, `AdapterTimeout` or `ConnectionFailed`, `ActiveRecord::LockWaitTimeout`, or `ActiveRecord::TransactionRollbackError`, such as `Deadlocked` | `PG::ConnectionBad` for a server that refused the connection, could not be reached, timed out, is starting up or shutting down, or has no connection free, or a temporary failure to resolve its host, `PG::AdminShutdown` or `PG::CrashShutdown` for a server that ended the query, `PG::IdleInTransactionSessionTimeout` for a session that it ended, and `PG::UnableToSend` for a query that could not be sent, since the connection was lost | `Mysql2::Error` of mysql2, or `Trilogy::Error` of trilogy, for a connection that was refused or lost, a temporary failure to resolve its host, too many connections, a server that is shutting down, a lock wait timeout, a deadlock, or a query that `KILL QUERY` or `max_execution_time` interrupted, also while mysql2 streams the rows of the query, `Mysql2::Error::TimeoutError` or `Trilogy::TimeoutError` for the `read_timeout` of the driver, and `Trilogy::EOFError` for a connection that the server closed | `SQLite3::BusyException` or `SQLite3::LockedException`, for a database that another connection has locked |

On JRuby, the adapters of AR-JDBC raise `ActiveRecord::JDBCError` for every failure of their driver, also for a
connection that could not be made, rather than `ActiveRecord::ConnectionNotEstablished`, apart from a database that does
not exist, or that the user may not use, which is `ActiveRecord::NoDatabaseError`, and a query that PostgreSQL cancels,
which is `ActiveRecord::QueryCanceled`. It is tagged by the `java.sql.SQLException` of the driver that it wraps:

* On PostgreSQL, by its SQLSTATE: `PermissionDenied` for a role or host that may not connect (`28000`), a password
  that the server rejects (`28P01`), or a table that the role may not read (`42501`), and `Unavailable` for a
  connection that could not be made, or was lost (`08001`, `08003` and `08006`), a session that the server ended for
  its `idle_in_transaction_session_timeout` (`25P03`), too many connections (`53300`), or a server that shut down,
  crashed, or is starting up (`57P01` to `57P03`). PgJDBC raises a connection that its configuration does not let it
  make, such as one that requires TLS of a server without it, as `08004`, which is not tagged, as with `pg`.
* On MySQL, by the error number of the server, as for `mysql2`, and as `Unavailable` for a connection that Connector/J
  could not make, or lost, which it raises without a number.
* On SQLite, by the result code of SQLite: `SQLITE_BUSY` and `SQLITE_LOCKED` are `Unavailable`, and `SQLITE_PERM` and
  `SQLITE_AUTH` are `PermissionDenied`.

Whatever the database, an exception of a driver is first tagged by the exceptions of Java that caused it: a host that
does not resolve, a `java.net.UnknownHostException`, is not tagged, apart from a temporary failure to resolve it, nor is
a failure of TLS that a retry does not change, such as a certificate that the connection does not trust, or no protocol
in common, as with `pg`, while any other failure of input or output, a `java.io.IOException`, such as a
connection that was refused, reset, or lost while the rows were read, also during TLS, is `Unavailable`. So is a
connection that AR-JDBC could not make again as it retried a statement, which it raises with the exception of Java that
caused it, rather than a `java.sql.SQLException`.

The exception of a driver is tagged whether Active Record raised it, or an exception whose `#cause` it is. mysql2 raises
an error that ends the rows of a query while it streams them with its message alone, so that the error of MySQL is told
by its message, which the server says in English, unless its `lc_messages` says otherwise. A connection that could not
be made is tagged as its driver says of the exception that caused it, since Active Record names it by what the message
of the driver includes, rather than by what failed: for example, it names a host that does not resolve, whose name
includes that of the user, as a user name or password that the database rejects. On PostgreSQL, the connection is tagged
by the last address that it tried, such as the second address of `localhost`, so that a database that does not exist
there is not `Unavailable` because the first address refused the connection. Its `#display_name` names the model of the
query, such as `"Order query"`. A table, column or database that does not exist, a host that does not resolve, a
role or shard without a database, and on PostgreSQL a failure of TLS that a retry does not change, such as TLS that the
server does not have, or a certificate that is not trusted, are mistakes in the code or the configuration, so they raise
their exception without a tag. As for a path, an exception that the block raises is never tagged.

## What each stream raises

The exception that each stream raises when it cannot read the data, which is tagged with the kind of failure:

| Stream | `Corrupt` | `MissingEntry` | `MissingKey` |
|--------|-----------|----------------|--------------|
| `.gz`, `.gzip` | `Zlib::GzipFile::Error`, such as its `Zlib::GzipFile::CRCError` or `NoFooter`, or `Zlib::DataError` | Never | Never |
| `.bz2` | `Bzip2::FFI::Error::DataError`, such as its `MagicDataError`, or `Bzip2::FFI::Error::UnexpectedEofError`, or `IOStreams::Errors::StreamFailure` for empty data | Never | Never |
| `.zst` | `RuntimeError` | Never | Never |
| `.zip` | `IOStreams::Errors::StreamFailure` for a file whose size or CRC32 is not the one that the zip file records, though on MRI rubyzip raises its own error instead, which is kept: from 3.9 `Zip::EntrySizeError` for a compressed file larger than the zip file records, as soon as more than that has been read, and from 3.10 `Zip::EntryCRCError` for one whose CRC32 is not the one recorded, and `Zip::Error` for one stored without compression that is smaller than the zip file records. For a file that is not a zip file, or data that cannot be decompressed, `Zip::Error` from rubyzip on MRI, such as `Zip::DecompressionError`, or, from rubyzip 3.7, `NoMethodError`, `TypeError` or `ArgumentError` for a zip file whose end record is cut short, and `IOStreams::Errors::StreamFailure` on JRuby, which reads zip files with Java | `IOStreams::Errors::StreamFailure` | Never |
| `.encrypted` | `IOStreams::Errors::StreamFailure` for data that is not `.encrypted` data, is changed, damaged or cut short, or has more data after its final frame, or after the footer of a signed file, whose encryption context lacks a pair that the `context` option requires, a signed file whose signature does not verify, or that lacks its footer or a valid public key, a file that is not signed but holds a public key, or data that uses a part of the format that IOStreams does not read: version 1 of the format, content that is not framed, a frame length over 16 MiB, or more than 16 wrapped data keys | Never | `IOStreams::Errors::StreamFailure` when no keyring unwraps any of the file's data keys, naming the key of each one, unless a keyring raised a failure of its own, tagged with its kind, which is raised instead |
| `.enc` | With symmetric-encryption 5, which tags its own exceptions, see [Streaming with IOStreams](https://encryption.reidmorrison.com/files.html#streaming-with-iostreams): `SymmetricEncryption::DecryptionError` for data that it cannot decrypt, the exception of a header that is not valid, or `Zlib::Error` for compressed data that it cannot decompress. With symmetric-encryption 4: `OpenSSL::Cipher::CipherError`, or the exceptions of `.gz` for compressed data. With either, `IOStreams::Errors::StreamFailure` for empty data | Never | With symmetric-encryption 5, `SymmetricEncryption::UnknownVersionError` for a version of the cipher that is not configured, and `SymmetricEncryption::ConfigError` when no cipher is configured. With symmetric-encryption 4, `SymmetricEncryption::CipherError` for a version of the cipher that is not configured |
| `.xlsx`, `.xlsm` | `IOStreams::Errors::StreamFailure` for a workbook of Excel 97-2003 (`.xls`) or one protected by a password, whose message says so; `Zip::Error` from rubyzip, which opens the spreadsheet, for any other file that is not a zip file; `IOStreams::Errors::StreamFailure` tagged as `MissingEntry` for a `sheet_name` that no worksheet has; or `IOStreams::Errors::StreamFailure` for a zip file without the parts of a spreadsheet, a part whose size or CRC32 is not the one that the spreadsheet records (rubyzip, which reads the parts on every platform, raises its own error instead, which is kept: from 3.9 `Zip::EntrySizeError` for a compressed part larger than the spreadsheet records, and from 3.10 `Zip::EntryCRCError` for one whose CRC32 is not the one recorded, and `Zip::Error` for one stored without compression that is smaller than the spreadsheet records), a part whose XML is not well formed, is not UTF-8, or declares a document type, or a cell after Excel's last column, XFD | Never | Never |
| `.pgp`, `.gpg` | `IOStreams::Pgp::Failure` for data that is not PGP data, is cut short, including a signature that is cut short, which gpg itself does not report, or was changed, such as integrity protection or a signature that does not match it, or for data without integrity protection, unless `ignore_mdc_error: true` is supplied | Never | `IOStreams::Pgp::Failure` for a secret key that is not in the keyring, a passphrase that is missing or wrong, or the public key of a signature that is not in the keyring |
| `.parquet` | `RuntimeError` from the parquet gem, which raises it for a file that is not Parquet, or is damaged or cut short, or `IOStreams::Errors::StreamFailure` for a damaged file that makes the gem panic | Never | Never |

An AWS KMS keyring of an `.encrypted` file, when reading or writing it, tags the exception of `aws-sdk-kms`, keeping its
class: as `Unavailable` when KMS could not be reached, such as `Seahorse::Client::NetworkingError`, or could not handle
the request at the time, such as `Aws::KMS::Errors::ThrottlingException`, `KMSInternalException`,
`DependencyTimeoutException` or `KeyUnavailableException`, or a `429`, `500`, `502`, `503` or `504` response, once the
AWS SDK has retried the request; and as `MissingKey` for any other request that KMS refuses, such as
`Aws::KMS::Errors::AccessDeniedException`, `DisabledException` or `NotFoundException`, or without credentials,
`Aws::Errors::MissingCredentialsError`. A wrapped data key that its key does not decrypt is not the keyring's, so
reading raises `MissingKey` naming the key when no other keyring unwraps a data key of the file.

The PGP stream tells why gpg failed from gpg's status, which does not depend on the locale. A PGP file that was not
signed by the `signer`, or that gpg does not trust, raises `IOStreams::Pgp::Failure` without a kind of failure, since
only PGP checks who signed a file.

Rescue the kind of failure rather than these exceptions: they belong to the gem of the stream, which a newer
version of IOStreams can replace with another, and the zip stream already raises different ones on MRI and JRuby.

## The exception is kept

The tag does not replace the exception, so its class and attributes stay the same, and code that rescues it by its
own class still works:

~~~ruby
begin
  IOStreams.path("s3://my-bucket/imports/orders.csv").read
rescue IOStreams::Errors::NotFound => e
  e.class        # => Aws::S3::Errors::NoSuchKey
  e.code         # => "NoSuchKey"
  e.display_name # => "s3://my-bucket/imports/orders.csv"
  e.message      # => "s3://my-bucket/imports/orders.csv: The specified key does not exist."
end
~~~

* `#display_name` is the path that failed, without any user name, password or query, which can hold credentials,
  see [Operations on the name](path#operations-on-the-name). For a failure of a stream, it is the file whose data the
  stream could not read, when the stream knows its name, as the zip, spreadsheet and PGP streams do: the display name
  of the path, such as `s3://my-bucket/imports/orders.zip`, or the file name of a stream, set with `#file_name`. It is
  `nil` for the other streams, whose message is that of the gem, such as `not in gzip format`.
* The message starts with the display name, unless it already includes it, so that a log of the exception names
  the file. For example the message from S3 does not name the key, while that of `Errno::ENOENT` already names the file.

The same holds for the failure of a stream, which keeps the class that the gem raised, as in v2.1:

~~~ruby
begin
  IOStreams.path("orders.csv.gz").read
rescue IOStreams::Errors::Corrupt => e
  e.class   # => Zlib::GzipFile::Error
  e.message # => "not in gzip format"
end
~~~

## Examples

Skip a file that has not arrived yet, and process it on the next run:

~~~ruby
def import(path)
  path.each(:hash) do |record|
    Order.import(record)
  end
  path.delete
rescue IOStreams::Errors::NotFound
  logger.info("Waiting for #{path.display_name}")
end
~~~

Check that a file exists before reading it. `#exist?` returns `false` for a file that does not exist on every
storage, instead of raising. It still raises `PermissionDenied` when the storage does not permit the check:

~~~ruby
path.read if path.exist?
~~~

Likewise `#size` raises `NotFound` for a file that does not exist, like `File.size`, while `#size?` returns `nil`,
like `File.size?`:

~~~ruby
path.size  # raises IOStreams::Errors::NotFound when the file does not exist
path.size? # => nil when the file does not exist, or is empty
~~~

Report a problem with the credentials or permissions, which retrying will not fix:

~~~ruby
begin
  IOStreams.path(ENV.fetch("EXPORT_PATH")).write(report)
rescue IOStreams::Errors::PermissionDenied => e
  raise(ConfigurationError, "Check the credentials and permissions for #{e.display_name}")
end
~~~

The exception from the storage is the `#cause` of the `ConfigurationError`, so it is still logged with it.

Retry when the storage is unavailable, such as a server that is restarting:

~~~ruby
attempts = 0
begin
  IOStreams.path(ENV.fetch("EXPORT_PATH")).write(report)
rescue IOStreams::Errors::Unavailable => e
  attempts += 1
  raise if attempts >= 3

  logger.warn("Retrying in #{2**attempts} seconds: #{e.message}")
  sleep(2**attempts)
  retry
end
~~~

Writing again is safe: S3 and HTTP only store a file once it has been written completely, a local file that fails
part way is removed, and SFTP uploads the whole file again, replacing the part that an interrupted upload left on the
server. Retry only on `Unavailable`, and not on `NotFound` or `PermissionDenied`, which retrying will not fix, or on a
host name that does not resolve, which is not `Unavailable`.

Log any failure of the storage, with the path that failed:

~~~ruby
begin
  IOStreams.join("exports", "daily.csv").write(report)
rescue IOStreams::Errors::StorageError => e
  logger.error("Export to #{e.display_name} failed", e)
  raise
end
~~~

## AccessDenied is not a PermissionDenied

IOStreams raises `IOStreams::Errors::AccessDenied` itself, before it accesses the storage, when a path is not within
the allowed paths of the application, see [Allowed paths](security#allowed-paths), and when SFTP `#delete_all` refuses
to delete an entry whose name, as the server listed it, could refer to a file outside the directory, once it has
deleted everything else.
`IOStreams::Errors::PermissionDenied` is a failure of the storage, such as a file that the credentials cannot read.

They are kept apart, so that rescuing `PermissionDenied`, for example to report a configuration problem, does not
also rescue an attempt to access a path that the application does not allow, such as a file name supplied by a user.

## Notes

* Only the failure of a path's own request of its storage is tagged. An exception raised by the block that you
  supply, such as `Errno::ENOENT` when it reads a configuration file within `path.reader { ... }`, is not tagged,
  so it is not mistaken for a failure of the path.
* An exception keeps the tag and display name of the path that failed first. For example, when the block reading one
  path reads another path that does not exist, the display name is that of the other path.
* On S3, a key that does not exist raises `PermissionDenied`, rather than `NotFound`, when the credentials do not
  have the `s3:ListBucket` permission for the bucket, since S3 then responds `403 Forbidden` instead of
  `404 Not Found`. Grant `s3:ListBucket` to tell a missing file apart from one that cannot be read.
* When copying within S3 with `convert: false`, a source that does not exist is tagged with the display name of
  the source, and any other failure with that of the target. When a local file cannot be moved because the target
  directory cannot be written to, the failure is tagged with the display name of the target.
* A local file is never `Unavailable`.
* The AWS SDK retries a request that S3 could not handle, or that could not reach it, before it raises `Unavailable`.
* A host name that does not resolve, such as a mistyped host, is not `Unavailable`, since the same request will fail
  again: a `Socket::ResolutionError`, or a `Seahorse::Client::NetworkingError` caused by one, is `Unavailable` only
  when its `error_code` is `Socket::EAI_AGAIN`, a temporary failure of name resolution, which is how Linux, with glibc
  or musl, reports a DNS server that cannot be reached, or a network without DNS. The `sftp` program's
  `ssh: Could not resolve hostname`, and PostgreSQL's `could not translate host name`, are likewise `Unavailable` only
  for "Temporary failure in name resolution", or musl's "Try again". JRuby has no `Socket::ResolutionError`, so a
  `SocketError` there is always `Unavailable`. A host that resolves only on a private network, such as over a VPN,
  does not resolve while that network is down, so it is not `Unavailable` then either.
* Reading an HTTP path reads the response as the block reads it, so a connection that fails part way through raises
  from within the block, once some of the data has been processed. A connection that closes before the whole body
  has been received raises `IOStreams::Errors::CommunicationsFailure` tagged as `Unavailable`, as does a body that is
  shorter than its `Content-Length`. A failure raised by the block itself is not tagged.
* An HTTP response that cannot be decompressed, see [Reading a url](path#http-reading), raises
  `IOStreams::Errors::CommunicationsFailure` without a tag, since the whole response was received, so sending the
  request again returns the same response.
* A frozen exception cannot be tagged. The tag is kept when the exception is marshaled, but not by `#dup`.
* Likewise a stream tags only the exceptions of its gem. An exception raised by the block that
  you supply, such as a `Zlib::GzipFile::Error` from another gzip file that it reads, is not tagged.
* The failure of a stream that reads another stream keeps its tag. For example, data that cannot be decrypted within
  `orders.csv.gz.enc` raises the exception of `.enc`, which the gzip stream reading it does not tag again.
* An `.encrypted` file names the key that wraps each of its data keys, so a file whose key no registered keyring
  holds raises `MissingKey`, as does a keyring of the right name with other key material, since the data key does
  not unwrap with it. A changed wrapped data key cannot be told apart from other key material, so a file whose
  wrapped data keys of the registered keyrings, or whose encryption context, was changed also raises `MissingKey`,
  while a change anywhere else in the file raises `Corrupt`, as does a changed encryption context that no longer holds
  a pair that the `context` option requires. A changed data key wrapped by a Symmetric Encryption keyring whose cipher
  is not authenticated, such as the gem's default, AES-256-CBC, can also decrypt to another data key, which the file's
  key commitment rejects as `Corrupt`. A Symmetric Encryption keyring whose gem has no cipher configured, once the
  keyring is built, raises `MissingKey` when writing as well as reading, keeping the class of the gem's
  `SymmetricEncryption::ConfigError`.
* A key for `.enc` that is not the one that the data was encrypted with also raises `Corrupt`, since the cipher
  cannot tell it apart from corrupt data, while a version of the cipher that is not configured raises `MissingKey`.
  For PGP, gpg tells them apart: a session key that does not decrypt with the key that it names is a damaged packet,
  which raises `Corrupt`.
* A stream can only report the corruption that it, or its gem, detects. A damaged frame of `.zst` data without the
  checksum of its content, which `.zst` written on MRI does not have, is not detected, nor is most damage to the values
  within the data pages of a Parquet file, which the parquet gem reads as other values.
* The parquet gem raises a plain `RuntimeError` for every failure, without a class of its own, so IOStreams tags only a
  `RuntimeError` that the gem raised while the block was not running, and that is not an operating system error. Some
  damaged Parquet files, such as one with a single byte changed, make the Rust code of the parquet gem 0.9 panic,
  which it raises as Ruby's `fatal`, which `rescue StandardError` does not rescue, and which can stop the process. So
  IOStreams raises `IOStreams::Errors::StreamFailure`, tagged with `Corrupt`, instead, whose `cause` is the panic, and
  whose message ends with that of the panic, which the gem also writes to the standard error of the process. Such a
  file can still have a schema that `#infer_schema` reads without error, so checking its schema does not screen it.

## Storage registered with `IOStreams.register_scheme`

A path class registered with `IOStreams.register_scheme` can tag the failures of its storage the same way, see
[Failures of the store](extending#failures-of-the-store).

## Formats registered with `IOStreams.register_extension`

A reader registered with `IOStreams.register_extension` can tag the failures of the library that reads its format the
same way, see [Failures of the format](extending#failures-of-the-format).
