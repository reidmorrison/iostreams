---
layout: default
title: Copying and Moving Files
description: >-
  Copying and moving files between storage locations with copy_from, copy_to and
  move_to, converting their compression, encryption and format on the way.
---

**Contents**

* TOC
{:toc}

`#copy_from` copies a file into the path, and `#copy_to` copies the path into another file. Both read the source a
block at a time while they write the target, so a file of any size can be copied, and both apply the streams of each
file name, so a copy can also convert the file:

* from one storage location to another, such as from SFTP to S3;
* from one compression or encryption to another, such as from `.gz` to `.pgp`;
* from one format to another, such as from CSV to JSON or Parquet, see
  [Converting rows and records](#converting-rows-and-records).

## Copying a file

Decompress `example.csv.gz` into `example.csv`:

~~~ruby
IOStreams.path("example.csv").copy_from("example.csv.gz")
~~~

The source can be a file name, a path, or an IO. Encrypt a file with PGP so that only `receiver@example.org` can
read it:

~~~ruby
target = IOStreams.path("example.csv.pgp").option(:pgp, recipient: "receiver@example.org")
target.copy_from(IOStreams.path("example.csv"))
~~~

Copy a file from SFTP to S3, decrypting it on the way:

~~~ruby
source = IOStreams.path("sftp://sftp.example.org/outbound/orders.csv.pgp").option(:pgp, passphrase: ENV.fetch("PGP_PASSPHRASE"))
source.copy_to("s3://my-bucket/imports/orders.csv")
~~~

When a file name has no extensions to say how it is stored, set its streams with `#stream`. Here `CUSTOMER_DATA` was
encrypted with Symmetric Encryption, and is encrypted as `.encrypted` instead, with the keyring registered as
`:default`, see [Moving from `.enc`](encryption#moving-from-enc):

~~~ruby
input = IOStreams.path("CUSTOMER_DATA").stream(:enc)
IOStreams.path("customer_data.csv.encrypted").copy_from(input)
~~~

A copy without a mode returns the number of bytes copied, as written to the target before its streams.

A copy without a mode into a file of another format, such as `people.csv` into `people.json` or `people.parquet`,
copies the rows, as the `:array` mode does, see [Converting rows and records](#converting-rows-and-records), so that
the target is a file of its own format, rather than CSV text in a JSON or Parquet file, and returns the number of rows
copied, the header row of a CSV source included. A Parquet or fixed width target needs a schema for that, its own or
one that the source declares, as in the `:array` mode. These are copied as they are:

* a source or target whose format is not known, such as an IO or a `.txt` file;
* a source and target of the same format, such as `people.csv` into `people.csv.pgp`;
* a spreadsheet to or from CSV, since its text is CSV;
* a source or target read or written as it is stored, with `#raw`;
* a source or target whose rows are the text of each line as it is, `format(:text)`, or Ruby objects, `format(:hash)`
  or `format(:array)`.

To keep the text of the source in a file of another format, copy it with `mode: :line`, which keeps the streams of
each, or set the format of the target to that of the source, such as `IOStreams.path("people.json").format(:csv)`.

The source of a copy that holds rows rather than bytes, such as an Active Record relation or a slice, is always copied
as the `:array` mode copies it, whatever the format of the target.

The source of a copy in the `:array` or `:hash` mode can also be an Active Record relation, whose rows are read with
one query, and written by the types of its columns, see [Exporting queries](queries):

~~~ruby
orders = Order.where(paid: true).select(:id, :amount, :created_at)
IOStreams.path("s3://my-bucket/exports/orders.parquet").copy_from(orders, mode: :hash)
~~~

## Copying as stored

`convert: false` copies the data as it is stored, without applying the streams of either file name, such as to
download a zip file without unzipping it:

~~~ruby
IOStreams.path("downloads/sample.json.zip").copy_from("https://example.com/files/sample.json.zip", convert: false)
~~~

A copy as stored takes no other options, so any other option raises `ArgumentError`. A copy between two S3 paths with
`convert: false` asks S3 to copy the object itself, without reading it, for an object smaller than 5GB.

## Converting rows and records

With a mode, a copy reads the source, and writes the target, a line, a row or a record at a time, so that it converts
the format too. Copy a CSV file into JSON, parsing and rendering each record:

~~~ruby
IOStreams.path("target_file.json").copy_from("source_file.csv", mode: :hash)
~~~

The mode is one of:

* `:line`, which copies each line;
* `:array`, which copies each row, after the header row of the source, which gives the target the columns of its
  rows: the header row of a file with one, such as CSV, the keys of the first record of a JSON or Parquet file without
  a schema, or the names of the fields of a file without a header row, such as fixed width;
* `:hash`, which copies each record, so that the target writes the value of each key in its column.

Both copy between any of the formats, such as JSON into CSV:

~~~ruby
IOStreams.path("people.csv").copy_from("people.json", mode: :array)
~~~

Use `:hash` for JSON whose records do not all have the same keys, since a row has no column for a key that the first
record does not have, so the `:array` mode raises `IOStreams::Errors::InvalidHeader` for it. A blank row of the
source, such as an empty line or a line of only commas, is skipped, see [Blank rows](streams#blank-rows). Each row is
written in the format of the target, so a value of a row beyond its header row, such as the `3` of `1,2,3` under the
header row `a,b`, is not written to JSON, whose records are keyed by the header row, and PSV writes a line break within
a value as a space, and a `|` within it as `:`, since PSV does not quote its values.

## Choosing the columns

The other options of a copy are used to write the target, and the source is read with the settings of its own path,
so describe each file on its own path: its format, encoding and [schema](schemas). To choose the columns that
are written, and their order, set a schema on the target, whose fields are the columns written:

~~~ruby
target = IOStreams.path("people.json").schema(
  fieldsMatch: "subset",
  fields:      [
    {name: "name"},
    {name: "age"}
  ]
)
target.copy_from("people.csv", mode: :hash)
~~~

`fieldsMatch: "subset"` skips the other columns of the source. A CSV file without a header row is described by a
schema with `header: false` on its path, whose fields are its columns, in order:

~~~ruby
source = IOStreams.path("people.csv").schema(
  header: false,
  fields: [
    {name: "name"},
    {name: "age", type: "integer"}
  ]
)
IOStreams.path("people.json").copy_from(source, mode: :hash)
~~~

A target with neither a schema nor a [contract](contracts) of its own takes the types of the rows that the copy reads,
when the source has them: the contract that the source is read through, otherwise the schema set on the source, also
on a file of text, such as CSV or a spreadsheet, otherwise the schema of a source of typed rows, such as a Parquet file,
an [Active Record query](queries#keeping-the-types-of-the-columns), or a slice of typed values. So a Parquet file
copied to another keeps the type of each column that holds values of one type, CSV writes each number with its
decimals, and a spreadsheet writes the clock of the `timeZone` of a field to each cell:

~~~ruby
# The source's contract gives the Parquet columns their types.
class Order < IOStreams::Contract
  field :id,     :integer
  field :amount, :number, decimals: 2
end

source = IOStreams.path("orders.csv").as(Order)
IOStreams.path("orders.parquet").copy_from(source, mode: :hash)

# A typed source gives them its own.
IOStreams.path("archive/orders.parquet").copy_from("orders.parquet", mode: :hash)
~~~

~~~ruby
source = IOStreams.path("ny.xlsx").schema(
  fields: [
    {name: "at", type: "datetime", timeZone: "America/New_York"},
    {name: "amount", type: "number", decimals: 2}
  ]
)
# Each cell holds the clock of New York, such as 09:30, as the source's cell does.
IOStreams.path("copy.xlsx").copy_from(source, mode: :hash)
# 2026-07-01T09:30:00-04:00,12.50
IOStreams.path("copy.csv").copy_from(source, mode: :hash)
~~~

A file of text, such as CSV, or of values that each have their own type, such as JSON or a spreadsheet, without a
schema gives nothing, since its types are never guessed, so a Parquet target needs a schema or a contract, and raises
`ArgumentError` before it is opened without one, so that an existing file is kept.

* The contract or schema is handed on without what says how the source writes its text, such as the `format` of a
  date, the `trueValues` and `falseValues` of a boolean, the `groupChar` of a number and the missing values, so that
  the target writes its own, such as a date in ISO 8601. It keeps the `timeZone` of a `datetime` or `time`, which says
  which clock its values are, so that a spreadsheet target writes the clock of the zone to each cell, as the source
  read it, see [Time zones](schemas#time-zones).
* A schema set on the source is handed on without what lays out its file, `header` and the `width` and `start` of a
  field, and without the fields that only hold the place of a column, `skip: true`, so that the target writes its own
  layout, such as a header row of the names of the fields to a CSV file copied from one without a header row.
* A column of a Parquet file of lists, maps or structs is an `array` or `object`, which another Parquet file holds as
  JSON text, and a column of binary values is of type `any`, which Parquet cannot write without a schema on the target
  that gives its type.
* A copy in the `:line` mode copies the lines as they are, so it hands on nothing.

An option that only applies when reading, such as `buffer_size:`, raises `ArgumentError` for a copy, rather than being
ignored, see [Settings on the path, options for each call](streams#settings-on-the-path-options-for-each-call).

## Moving a file

`#move_to` copies the file as it is stored, see `convert: false` above, and then deletes it, so the file keeps its
name's format, compression and encryption, and returns the target path:

~~~ruby
IOStreams.path("uploads/orders.csv.pgp").move_to("s3://my-bucket/archive/orders.csv.pgp")
~~~

It creates the directories of the target first, and moving onto the same file, by any name, raises `ArgumentError`,
rather than deleting it. So does moving a local file onto an existing directory, rather than into it, as `mv` would:
join the name of the file to the directory, such as `path.move_to(IOStreams.path("archive").join(path.basename))`.
A move within S3 copies the object within S3, with the client and options of the target, such as its `acl:`, and a
move between local files renames the file.

## When a copy fails

* The source is opened before the target, so a source that does not exist, or cannot be read, raises before the target
  is changed. A missing source raises `IOStreams::Errors::NotFound`, wherever it is stored, see [Errors](errors).
* When the copy fails part way, the target is not left with part of the file: a local file is removed, an S3 upload
  is aborted, and an SFTP or HTTP file is not uploaded. An existing target is only replaced once the copy completes on
  S3 and HTTP.
* A move only deletes the source once the copy completed.

## Copying a directory

`#each_child` lists the files of a directory, and `#relative_path_from` names each one relative to the directory, to
copy them into another store:

~~~ruby
source = IOStreams.path("/var/exports")
target = IOStreams.path("s3://my-bucket/exports")

source.each_child("**/*") do |file|
  target.join(file.relative_path_from(source)).copy_from(file, convert: false)
end
~~~

The name of each file that `#each_child` lists stays within the target, on every store, even with `hidden: true`, and
when whoever writes to the source chooses names such as an S3 key `exports/../a.csv`, which is skipped, see
[Listing files](path#listing-files). The pattern itself is the application's own, so keep untrusted input out of it.
A key with a repeated `/`, such as `exports/2024//a.csv`, is copied to `2024/a.csv` on a local target, where it
replaces the copy of `exports/2024/a.csv`, if both exist.
