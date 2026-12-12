# Changelog

All notable changes to this project are documented here.

This project adheres to [Semantic Versioning](https://semver.org/).

## [2.2.1] - 2026-12-12

### Security

- **SFTP: a password is no longer written to the input of `sftp`**, from which it reads its batch commands, and which runs a line that starts with `!` in the local shell. Reading and writing with a password wrote it as the first line of that input, for `sshpass` to read, then waited 5 seconds, and 2 more before a download. When the server did not ask for a password, `sshpass` never read it, so `sftp` ran it as a command, and when it did, `sshpass` read up to 40 bytes of the input at once, keeping only its first line, so that `sftp` could run what followed a line feed in a long password. So a password supplied by someone other than the application, such as each customer of a service that connects to their own SFTP server, could run commands on the application's host. `sshpass` now reads the password from its environment (`sshpass -e`), which the `sftp` and `ssh` processes that it starts can inherit, and which only the same user and root can read, never from the input of `sftp` or from its arguments, and reading and writing no longer wait for it. Reading or writing with a password that holds a line feed, a carriage return or a NUL, which `sshpass` cannot type at the password prompt, raises `ArgumentError` before the block is called, with a message that does not include the password; listing files with `#each_child`, which uses `net-sftp`, still takes any password. A password that is not a String, such as a number read from YAML, is taken as its text. `IOStreams::Paths::SFTP.sshpass_wait_seconds`, `.sshpass_wait_seconds=`, `.before_password_wait_seconds` and `.before_password_wait_seconds=` no longer have an effect, and report a deprecation warning: remove the setting.
- **S3 and SFTP `#each_child` skip a listed name that could leave a directory that it is joined onto.** S3 holds `.`, `..` and `/` in a key as ordinary characters, so whoever could write an object below the listed path could name a key such as `exports/../outside.csv`, which `#each_child("**/*", hidden: true)` returned as a child whose name within the path is `../outside.csv`, so an application that joined that name to another directory, such as to copy the directory, wrote outside it. A key `exports//outside.csv`, whose name within `exports` is `/outside.csv`, which `Pathname#+` reads as an absolute name, was returned even without `hidden: true`. An SFTP server could likewise list an entry named `../outside.csv`.
  - On S3, a key whose name within the path has a `.` or `..` name or a NUL, or starts with `/`, is now skipped, as a local path never lists one, while a key with a repeated `/` after its first name, such as `exports/2024//a.csv`, which stays within the directory, is still listed.
  - On SFTP, an entry is skipped unless each of the names in its name within the path is the name of a file or directory within the one before it: not empty, `.` or `..`, and without a NUL, so `a//b` is skipped too.
  - Each is logged as a warning, apart from the `.` and `..` that every SFTP server lists. Names are checked with `/` as the separator, so a target on Windows is not covered, and `File.expand_path` reads a name that starts with `~` as a home directory, so prefix it with `./` before expanding it. Without `hidden: true`, a wildcard did not match a `.` or `..` name.
- **A `number` or `integer` field raises `IOStreams::Errors::InvalidValue` for a number outside the range of IEEE 754 decimal128**, below `1e6145` in magnitude and `1e-6176` or more unless it is `0`, which holds every `Float` and every number of a decimal column of a database or a spreadsheet. A `number` is a `BigDecimal`, which holds the text `1e999999999` in a few bytes, while IOStreams writes its plain digits, which have no exponent, so that writing it to CSV or JSON built a billion characters, about 1 GB, for 11 bytes of text, and a JSON value of 20 bytes written to CSV took 200 MB. The range is checked wherever a field reads a number: from text, also an exponent beyond those that a `BigDecimal` holds, such as `1e99999999999999999999`, which was read as `Infinity`, from JSON, whose numbers a `number` field reads as `BigDecimal`s, and from a `BigDecimal`, `Integer` or `Rational` of another source. So is an `integer`, whose text of a million digits took seconds to read as an `Integer`, and whose digits are now counted first in a format of text, such as CSV, while JSON reads an integer before any field sees it. `decimals` of more than 6176, the digits after the decimal point of the smallest number of the range, raises `ArgumentError` when the schema is read, and `IOStreams::Errors::InvalidLayout` for a `:float` column of a fixed width layout, since it wrote that many zeros for each value. A field with `floatNumber: true` reads a `Float`, whose text is short whatever the number, so it keeps the range of a `Float`, beyond which a number is infinite. This changes what v2.2.0 read: a number outside the range, an `integer` of more than 6145 digits and `decimals` of more than 6176 now raise, see [Changes in behavior in v2.2](https://iostreams.reidmorrison.com/upgrading#changes-in-behavior). v3.0 has the same fix.
- **S3 `#each_child` yields only the keys within the path, as a directory.** It listed every key that starts with the key of the path, so `IOStreams.path("s3://bucket/reports").each_child("**/*")` also yielded `reports_2024.csv` and `reports_2024/a.csv`, objects outside `reports`, which an application that copies, moves or deletes each child then acted on. A key that only starts with the same characters as the path is no longer a child, as in v3.0. A key that holds a `#` or `?`, such as one built with `#join`, now lists its own children, where it listed those of the key before the `#` or `?`. An object is no longer its own child, as a local file is not, so `each_child` of the path of an object yields only the keys within it as a directory.

### Fixed

- **On JRuby, a deprecation warning names the line of an application that JRuby loads from a jar**, such as one packaged with Warbler, whose files JRuby names `uri:classloader:/`, such as `uri:classloader:/app/models/user.rb:4: warning: IOStreams: ...`. Previously every file in a jar was taken for one of the standard library of JRuby, which JRuby loads from its own jar under `uri:classloader:/META-INF/jruby.home/lib/ruby/stdlib/`, so the warning for a deprecated method or option named a line further out in the call stack, such as one of a gem that called the application, or no line at all when the rest of the call stack was in the jar too, and a call that the application made there to a method of the stream that a reader block receives that v2.2 deprecates, such as `#rewind` of a `.gz` stream read in the `:stream` mode, reported nothing, as for a call that the standard library makes. A file in a jar named `delegate.rb` or `forwardable.rb`, of the application, or of a gem, such as one installed into the home of JRuby in a jruby-complete jar, was also taken for a delegator of Ruby, whose line the warning skipped.

## [2.2.0] - 2026-11-07

v2.2 prepares applications for v3.0: it adds the methods that replace those that v3.0 deprecates or removes, so that
an application can move to them before it upgrades. What is deprecated still works as before: using it reports a Ruby
deprecation warning, which Ruby shows only while `Warning[:deprecated]` is on. It is off by default, but on in tests run
with Minitest or test-unit, which show the warnings on `$stderr`, including for the calls that another gem makes, such
as Rocket Job 7.0. Apart from these warnings, it changes no existing behavior, other than those under Changed and Fixed.

It adds `#schema`, which describes the rows and records of a file as v3.0 does, so that code that uses one keeps
working after an upgrade. Without a schema, files are read and written as before: the same results, exceptions and
internal interfaces.

### Added

- **`#raw` reads and writes the data as it is stored**, applying no streams, neither those that the file name implies nor any set with `#stream` or `#option`, and no encoding, for example to checksum a compressed file as it is stored, `Digest::SHA256.hexdigest(IOStreams.path("data.csv.gz").raw.read)`, or to write data that is already compressed, `IOStreams.path("data.csv.gz").raw.write(gzipped)`. Setting a stream, option or encoding after it raises `ArgumentError`, since the data is as stored. `#raw?` returns whether `#raw` was called. It replaces `stream(:none)`, which still works.
- **`#encoding` sets the encoding of the text that the application reads or writes**, and the other options of the encode stream, for example `IOStreams.path("export.csv").encoding("UTF-8", cleaner: :printable, replace: "")`. Unlike `option(:encode, ...)`, it keeps working after `#stream`, and for a stream without a file name, and unlike `stream(:encode, ...)`, it keeps the streams taken from the file name, so `IOStreams.path("data.csv.gz").encoding("BINARY")` is still decompressed. The encode stream is applied closest to the application, with the same options and the same results as `option(:encode, ...)`. Each call merges its options with those already set, `stream(:none)` and `remove_from_pipeline(:encode)` remove them, and an option that the encode stream does not take raises `ArgumentError`, as does a value that it does not accept, such as an encoding that Ruby does not know, or a `cleaner` that is neither the name of a built-in rule nor a Proc, when it is set, rather than once a writer has replaced the file. Without any arguments, `#encoding` returns the encoding that was set, or nil, like `IO#encoding`. It replaces `option(:encode, ...)` and `stream(:encode, ...)`, which still work.
- **`#schema` gives the type of each field of rows and records**, a [Frictionless Table Schema](https://datapackage.org/standard/table-schema/), as a Hash, or as the path or url of a JSON file in any store, which is read the first time that a reader or writer needs it. Reading rows and records with a schema returns each value as its type, `string`, `integer`, `number`, which is a `BigDecimal`, or a `Float` with `floatNumber: true`, `boolean`, `date`, `datetime`, `object`, which is a `Hash` read from the text of a JSON object, `array`, which is an `Array` read from the text of a JSON array, or `any`, and writing them writes each value in the text form of its type, for every format, with an `object` or an `array` as its JSON text, or in JSON as itself, and a `Hash` or an `Array` of an `any` field as JSON in a format of text, such as `{"a":1}`. JSON writes numbers and booleans as themselves, with all of the digits of a `number`, such as `12345678901234567.89`, and the digits after the decimal point that its `decimals` give, such as `12.50`, the same as CSV, rather than through a `Float`, including when ActiveSupport replaces how Ruby writes JSON, and reads them back with all of their digits, while the numbers of the other fields are still a `Float`. A `number` field accepts a `Rational`, which keeps every digit of a decimal that ends, and a fixed width file writes a number that is not finite, such as `NaN`, with spaces rather than zeros, so that it can be read back. A value that is not of the type of its field raises `IOStreams::Errors::InvalidValue`. A schema also gives the position of each field of a fixed width file, with the `width`, `start` and `truncate` of each field and the `width` of each line, which IOStreams adds to Frictionless, as it does `decimals`. The parts of Frictionless that IOStreams does not support yet, such as `primaryKey`, raise `ArgumentError`, rather than being ignored. An `integer` field also reads the text of a whole number with a decimal point, such as `12.0`, as a spreadsheet stores every number as a double. A `datetime` without an offset from UTC, or text in a `format` without a zone, is read as UTC, rather than in the time zone of the process. A `number` field needs the `bigdecimal` gem, which is a bundled gem from Ruby 3.4. The schema is held as it was set, a Hash or String as a frozen copy, so `#schema` returns it unchanged when the caller changes the Hash or String that it supplied. See [Schema](https://iostreams.reidmorrison.com/formats#schema).
- **The text of a file read with a schema is UTF-8.** Its values, and its lines read with `each(:line)`, are UTF-8 strings, rather than binary strings, so that its columns can be matched to the names of the fields in every language, and text that is not valid UTF-8 raises the new `IOStreams::Errors::InvalidEncoding`, which is an `Encoding::UndefinedConversionError`, naming the line that it is on, which its `#line_number` returns. An encoding set with `#encoding`, or the data read as it is stored with `#raw`, is taken as it is instead. Binary text written to the rows and records of a file with a schema, such as the values of a file without one that is copied, is written as UTF-8, unless it is not valid UTF-8 and an encoding is set with `#encoding`, which writes it instead, as it does without a schema, while lines written with `writer(:line)` are written as they are, as in IOStreams 3.0. Unlike IOStreams 3.0, a byte order mark is not removed, and a fixed width file counts the characters of its UTF-8 text, see [Schemas in IOStreams 2.2 and 3.0](https://iostreams.reidmorrison.com/formats#schemas-in-iostreams-22-and-30).
- **A schema with `header: false` describes a file without a header row**, whose columns are the fields of the schema, in order: reading takes every line as a row, and writing writes no header row. Since it is set on the path, every reader of the path reads the file that way, including `#copy_from` and `#copy_to`. `copy_from(source, mode: :array)` from such a file gives the target the names of the fields as the columns of its rows, so that a target with a header row, such as CSV, writes them as its header row, and one without, such as JSON, takes the keys of its records from them. A format without a header row, such as JSON or fixed width, ignores `header: false`. For a format with a header row, such as CSV, the columns of the file are then the fields in order, so a schema with `header: false` needs `fieldsMatch` `"exact"`.
- **A schema matches the columns of a file to its fields, and the keys of the records read are the names of its fields.** Each column of the header row, or key of a JSON record, is matched once to the field whose name it is, or whose `aliases` include it, otherwise to the field whose name or alias is the same once both are compared without their case, spaces and punctuation, with the forms of a character that Unicode treats as the same made the same, so that the field `first_name` matches the column `First Name`, and `email` matches `E-mail`, otherwise to the field whose name or alias is the same once both are cleansed as `cleanse_header` cleanses a header row, keeping the letters of every language, as IOStreams 3.0 cleanses one, so that the field `area_m` matches the column `Area (m²)`. `aliases` is a property that IOStreams adds to a field, for columns named another way, such as `["DOB", "Birth Date"]`. A column that could be two fields, or two columns that are one field, raise `IOStreams::Errors::InvalidHeader`, rather than guess or lose a value. Writing writes the names of the fields as the header row, in order, rather than the keys of the first record, and matches the keys of each record to the fields the same way, so that a file can have readable column names, such as `First Name`, while the code writes records whose keys are `first_name`. `writer(:array)` writes the header row itself, before the rows, as `writer(:hash)` does, and takes each row written as the values of the fields, in order. See [Matching columns to fields](https://iostreams.reidmorrison.com/formats#matching-columns-to-fields).
- **`keyType` forms the keys of the records read from the names of the fields of a schema**, a property that IOStreams adds: `string`, `cleansed`, which cleanses each name as `cleanse_header` cleanses a header row, such as `first_name` for `First Name`, `symbol`, or `cleansedSymbol`, such as `:first_name`. Without it the keys are the names as they are given, as before. The header row written is still the names of the fields, and a record written can be keyed by the keys of the records read. A schema held as JSON, or in a database such as MongoDB, has String names, so `IOStreams::Schema.from_layout` adds `keyType: "symbol"` to the schema of a layout whose keys are all Symbols, which keeps the Symbol keys of its records. See [Keys of the records read](https://iostreams.reidmorrison.com/formats#keys-of-the-records-read).
- **`extraColumns: "keep"` keeps the columns that a schema does not list**, a property that IOStreams adds, which `fieldsMatch` `subset` and `partial` otherwise skip: reading keeps them after the fields, by the key that `keyType` forms from each column, with their values as they are, and so it does the keys of each JSON record. With `subset`, a schema can then have no fields, to read every column. So `required_columns:` alone, which read every column, is a schema with `subset`, `extraColumns: "keep"` and `keyType: "cleansed"`, and `cleanse_header: false` alone one with `subset`, `extraColumns: "keep"` and no fields. Writing writes only the fields. Any other `fieldsMatch` raises `ArgumentError` for it, and so does `each(:array)` for JSON. See [Keeping the other columns](https://iostreams.reidmorrison.com/formats#keeping-the-other-columns).
- **A field with `skip: true` only holds the place of its column**, a property that IOStreams adds: reading leaves it out of the rows and records, and writing writes an empty value in its column, or leaves it out of a JSON record, so that a file without a header row, whose columns are the fields in order, can have a column that the code does not read, as a `nil` in `columns:` did. It takes only the properties that place its column, `name`, `aliases`, `width` and `start`, and raises `ArgumentError` for the others. See [Field properties](https://iostreams.reidmorrison.com/formats#field-properties).
- **With a schema, `each(:array)` yields its header row as an `IOStreams::Row::HeaderRow`**, an Array that says that it is the header row, of the keys of the fields of its columns, also for a file without a header row, such as fixed width or JSON, and `writer(:array)` with a schema takes one as the header row of the rows after it, whichever row it is, which it matches to the fields, so that the rows that `each(:array)` reads from a file with a schema can be written to another, whatever their formats. `copy_from(source, mode: :array)` and `copy_to` hand the target the header row of the source in the same way when either of them has a schema, also from a source without one, and skip the blank rows of the source. A target whose columns are supplied with `columns:` skips the header row, since its columns name the values of the rows instead, and a fixed width file with a layout in `#format_options` raises `IOStreams::Errors::InvalidHeader` for it, as it did for those rows before, rather than write blank values, since the layout does not match the columns of the header row to its keys: give it a schema instead. A copy between two files without a schema copies each row as before.
- **`fieldsMatch` says which columns a file with a schema can have, and must have**, as Frictionless defines it: `exact`, the default, the fields in order; `equal`, the fields in any order; `subset`, every field and other columns, which are skipped; `superset`, only fields, any of which can be missing; and `partial`, at least one field, and other columns, which are skipped. A file that does not match raises `IOStreams::Errors::InvalidHeader`, which lists each problem. It applies to the keys of each JSON record too, to the values of a row read after its last column, such as after a comma in a value that is not quoted, and when writing, to the keys of each record, the columns of the header row of the rows written, and the values of each row after its last column, which `subset` and `partial` skip. A value after the last column that is `nil`, or blank text, is not data, so it is ignored, and the columns without a name at the end of a header row are not columns. See [fieldsMatch](https://iostreams.reidmorrison.com/formats#fieldsmatch).
- **The `format` of a `date` or `datetime` field is a pattern of Python's strptime, as Frictionless defines it.** `%Y` reads exactly 4 digits, so that `31/10/26` raises `IOStreams::Errors::InvalidValue` with `%d/%m/%Y`, rather than reading the year 26, as do `%G` and the year of a directive that reads several, such as `%F` and `%c`, and `%y` reads exactly 2 digits, so that `1/2/5` raises with `%d/%m/%y`. The time of a `date` or `datetime` must be on a clock, as Python reads it, so that the hour `24` of `%H`, such as `24:00`, raises, rather than read the next day, or be ignored by a `date`, as Ruby's strptime does, and so does a leap second, `60` of `%S`, rather than read the second before it. `%f` reads 1 to 6 digits of microseconds and writes 6, which Ruby's strptime does not have. Nothing is read on the day that it is read, as Ruby's strptime reads the parts of a date that the text leaves out, such as `2026-11-02 09:30` for `09:30` with `%H:%M`, so that the same file read differently from one day to the next: a `format` that reads a day of the month, `%d` or `%e`, without a year, `%Y`, `%y` or `%G`, such as `%m/%d` or `%m/%d %H:%M`, raises `ArgumentError` when the schema is created, as Python's strptime does from 3.15, since it cannot read February 29, so add a year to it, and to the text, and so does one that reads an ISO 8601 week without its year, `%G`, its week, `%V`, and a weekday, such as `%u`, which give its date together, as Python's strptime requires, while a `date` or `datetime` whose `format` reads no year, such as `%H:%M`, `%m %H:%M` or `%I:%M %p`, is on 1900-01-01, the year, month and day that Python's strptime gives the parts that it leaves out, such as `1900-07-01 09:30` for `07 09:30` with `%m %H:%M`, the day of the year of `%j` counts from 1900-01-01, and a weekday or a week without a year, such as `%a` or `%U`, is ignored. A pattern that starts with `fmt:`, as Data Package v0 wrote it, has that prefix removed, as Frictionless says an implementation must, rather than every value raising, so that `fmt:default` is the default form, as frictionless-py reads it. Ruby's own directives, such as `%N`, `%L` and `%s`, still work, but other Frictionless tools do not read them, and `%s` reads whole seconds, ignoring a fraction after it. See [Field properties](https://iostreams.reidmorrison.com/formats#field-properties).
- **Empty text is a missing value, `nil`, in every type of a schema**, including a `string` or `any` field, which kept it, as the default `missingValues` of Frictionless, `[""]`, says, both when reading and when writing, so that empty text is written as a missing value: an empty value in CSV, such as `,21,` where `columns:` wrote `"",21,""`, and `null` in JSON. A required field raises `IOStreams::Errors::InvalidValue` for it, as it does for `nil`. Text of only whitespace is not missing: a `string` or `any` field keeps it, as before, and any other type, such as an `integer`, raises `IOStreams::Errors::InvalidValue` for it, rather than reading it as `nil`, both when reading and when writing, such as with `writer(:hash)`, `writer(:array)` or `copy_from` to a path with a schema. A row whose every value is blank, including text of only whitespace, is still a blank row, `nil`. See [Types](https://iostreams.reidmorrison.com/formats#types).
- **A number that is not finite is read and written as the Frictionless spec spells it.** A `number` field reads `Infinity` and `-Infinity`, as Ruby and JavaScript write them, and frictionless-py also reads them, whatever their case, as well as `NaN`, `INF` and `-INF`, and a field without a type, or a `string` field, writes a `Float` or `BigDecimal` that is not finite as `NaN`, `INF` or `-INF`, as a `number` field does, rather than Ruby's `Infinity`. JSON cannot hold a number that is not finite, so writing one to JSON, in a `number` field or a field without a type, raises `IOStreams::Errors::InvalidValue`, naming the field, rather than the json gem's `JSON::GeneratorError`, or the `null` that ActiveSupport writes, while one inside the value of a field without a type, such as a `BigDecimal` in a Hash, is written as its text, such as `"INF"`, and a `Float` inside the value of an `object`, `array` or `any` field, such as `{"limit" => Float::NAN}`, raises `IOStreams::Errors::InvalidValue`, naming the field, in every format, rather than the json gem's `JSON::GeneratorError`, or the `null` that ActiveSupport writes, since its JSON text cannot hold it, while text within it that is not valid UTF-8 still raises `JSON::GeneratorError`, as before. See [Types](https://iostreams.reidmorrison.com/formats#types).
- **A `datetime` field without a `format` reads a space in place of the `T`**, such as `2026-10-31 09:30:00`, as databases write it, and an offset from UTC without a colon, such as `+0530` or `-0500`, or of hours alone, such as `+05`, as PostgreSQL writes it, as well as `+05:30` and `Z`. Its seconds are still required, and a date without a time still raises `IOStreams::Errors::InvalidValue`, as do seconds, or minutes of an offset, of 60 or more, such as `23:59:60`, which was read as the next minute, and the hour `24`, which ISO 8601 allows for the end of a day, such as `2026-10-13T24:00:00`, which was read as the next day, and a lower case `t` or `z`, which frictionless-py also reads. It is still written with a `T`, and an offset with a colon, or `Z`, which is now also written for a `DateTime` at an offset of zero, as for a `Time` in UTC, since a `DateTime` does not tell UTC from another zone at that offset, rather than `+00:00`, by a `datetime` field, a field without a type, `any`, and within the value of an `object` or `array` field, and which a `datetime` field reads as a `Time` in UTC, while text that says an offset of zero, such as `+00:00`, or `+0000` read with a `format` that has `%z`, keeps it, as a `Time` does. See [Types](https://iostreams.reidmorrison.com/formats#types).
- **A `boolean` field reads the number `1` as true and `0` as false**, such as a number of JSON, also `1.0` and `0.0`, whatever its `trueValues` and `falseValues`, while any other number raises `IOStreams::Errors::InvalidValue`, which IOStreams adds, since Frictionless reads a `boolean` only from text, and `true` or `false`. **A `Hash` or `Array` of an `object` or `array` field is converted to what JSON holds of it**, so that a `:hash` source gives the same record as JSON: its keys become Strings, and a `Symbol`, `BigDecimal`, `Date`, `Time` or `DateTime` within it becomes the text that IOStreams writes for it to JSON, while any other value is kept as it is, so that a value of another class, such as a `Rational`, can differ from the value that its JSON text reads, which IOStreams also adds, since Frictionless keeps a dict as it is. Hashes and Arrays nested more than 100 deep, as JSON reads them, raise `IOStreams::Errors::InvalidValue`. See [Types](https://iostreams.reidmorrison.com/formats#types).
- **A `number` field with `decimals` rounds the number read to them**, as it rounds the number written, a `BigDecimal` half up, such as `12.35` for `12.345` with `decimals: 2`, and a `Float` as Ruby's `format` writes it, which rounds a `Float` whose text ends in 5 to the even digit, whatever its binary value, such as `0.12` for `0.125`, `0.02` for `0.025` and `2.68` for `2.675`, also a number that is not text, such as one of JSON or the `:hash` format, and the number written to the `:hash` and `:array` formats, so that a record read holds the number that is written. A number that rounds to zero is zero, rather than `-0.0`, which was written as `-0.00`. See [Field properties](https://iostreams.reidmorrison.com/formats#field-properties).
- **A `number` field writes a whole number without a decimal point**, such as `42` for the `Integer` `42`, the `Float` `42.0` or the text `42.0`, and `3` for the text `3`, as frictionless-py writes it, rather than `42.0` and `3.0`, while one with `decimals` still writes them, such as `42.00` with `decimals: 2`. It applies to every format of text: CSV, PSV, the numbers of JSON, and fixed width files, which zero fill it, such as `000042`. A `Float` written with an exponent drops the `.0` before it too, such as `1e+20`. See [Types](https://iostreams.reidmorrison.com/formats#types).
- **A spreadsheet read with a schema holds the number of each number cell**, to the 15 significant digits that Excel displays, or every digit of a whole number below 2^53, which a `Float` holds exactly, such as the card number `4111111111111111`, without its number format, such as `0.125` for `12.5%`, in plain digits, such as `0.0000001` rather than `1.0e-07`, and without a decimal point for a whole number, as v3.0 does, so that a `string` field reads the zip code `2134` as `2134`, rather than the text of the `Float` that creek reads, `2134.0`, and a `number` field reads `0.3` rather than `0.30000000000000004`. So does a number cell without a type, as Excel itself writes one, which creek read as text, and one of a format without decimals, which creek truncated, such as `12.5` rather than `12`. A cell of a date and time holds the time of its clock in UTC, in ISO 8601, such as `2026-10-25T09:30:00Z`, rather than in the time zone of the process, such as `2026-10-25 09:30:00 -0400`, so that a `datetime` field reads it, as a `date` field reads a cell of a date, such as `2026-10-25`, and a cell of a time of day holds the time of its clock, such as `09:30:00`. Which cells are dates and times is decided by their number formats, as v3.0 decides it, rather than as creek does, which takes every custom format with a letter of a date or a time as a date and time, so that a cell of a custom format of a date, such as `yyyy-mm-dd` or `dd/mm/yyyy`, holds its date, such as `2026-10-25`, which a `date` field reads, rather than a time at midnight, and one of a number with quoted text, such as `0.00" days"`, holds its number. Its lines read with a schema hold the same text. A spreadsheet read without a schema is read as before. See [Types](https://iostreams.reidmorrison.com/formats#types).
- **A field with `constraints: {required: true}` must have a value**, as Frictionless defines it: a header row or JSON record without the field raises `IOStreams::Errors::InvalidHeader`, whatever `fieldsMatch` is, and a value that is `nil`, or empty text, raises `IOStreams::Errors::InvalidValue`, when reading and when writing, including a blank record or row written, such as `{}`, while a blank row read is `nil`, as a blank line is. `allowBlank: true`, a property that IOStreams adds, lets a required field have blank values, while the header row, or each JSON record, must still have the field. The other constraints of Frictionless raise `ArgumentError`. See [Required fields](https://iostreams.reidmorrison.com/formats#required-fields).
- **With a schema, `columns:`, `allowed_columns:`, `required_columns:` and `cleanse_header:` raise `ArgumentError`**, since the schema describes the columns of the file on its path: its fields are the columns, `fieldsMatch` replaces `allowed_columns:` and `skip_unknown:`, and `constraints` replace `required_columns:`. A nil `columns:`, `allowed_columns:` or `required_columns:` is not supplied, and `skip_unknown:` only applies to `allowed_columns:`, so they are accepted, where they have no effect, and report a deprecation warning, see Deprecated, since v3.0 raises `ArgumentError` for them, whatever their value. `cleanse_header: nil` still raises, since nil does not cleanse the header row. They raise before the file is opened. `schema:` supplied to each call of `#each`, `#reader` or `#writer` raises `ArgumentError`, since it is set on the path, and so does a schema with the layout of a fixed width file in `#format_options`, when a reader or writer of the path is created.
- **Using a deprecated method or option reports a Ruby deprecation warning**, which names the line of the application that used it, and what to use instead, such as `app/jobs/export_job.rb:12: warning: IOStreams: stream(:none) is deprecated, use #raw ...`, see Deprecated. It is reported with `Kernel#warn` in the `:deprecated` category, so Ruby only shows it while `Warning[:deprecated]` is true: not by default, so production stays quiet, but in tests run with Minitest or test-unit, or with `RUBYOPT=-W:deprecated`. Extend `Warning` with a `warn` of your own to send them elsewhere, such as to a log. What is deprecated still works as before. See [Seeing deprecation warnings](https://iostreams.reidmorrison.com/upgrading#seeing-deprecation-warnings).
- **`#display_name` for every path** returns its full name without any credentials, for logging or display, such as `"sftp://example.org/a.csv"` for `sftp://jack:secret@example.org/a.csv?IdentityKey=...`. It removes the user name, password, query and fragment of an SFTP or HTTP url, which can hold credentials, such as the signature of a pre-signed url, or the `parameters:` of an HTTP path, and shows each byte of a name that is not valid UTF-8 as `\xHH`. `#to_s` still includes them, so that the path can be created again from it. `#inspect` displays this name too, see Fixed.
- **`IOStreams.redact_path_options` and `IOStreams.redact_stream_options`** return the options of a path or its streams with each secret replaced with `"[FILTERED]"`, for an application that stores a url and its options, or its streams, to create the path later, and displays them, such as Rocket Job's `CopyFileJob`. For example `IOStreams.redact_path_options("sftp://example.org/a.csv", password: "secret")` returns `{password: "[FILTERED]"}`. The path class of the url decides which of its options are secret: the SFTP `password` and `IdentityKey` ssh option, the S3 `secret_access_key` and customer encryption keys, and the HTTP `password` and `parameters`. Every value is replaced when the url is not valid, or when its scheme is registered with a class that does not declare its secrets. The reader and writer of each stream decide which of its options are secret, such as the PGP `passphrase` and `signer_passphrase`, and every value of a stream that is not registered, or options that are not a Hash, are replaced. As a precaution any option whose name contains `passphrase`, `password`, `secret`, `token`, `credential`, `auth`, `apikey` or `privatekey` is also replaced, and names match in any case, with or without `_` and `-`, so String names, as a database stores them, are replaced too. The options within a Hash option, such as `ssh_options:` or `client:`, are replaced the same way, as are those within an Array of Hashes or of `[name, value]` pairs. `#inspect` on a path hides the options of its streams the same way, so it now also hides those whose names contain `token`, `credential`, `auth`, `apikey` or `privatekey`, and every option of a stream that is not registered.
- **`IOStreams.tabular_formats` returns the names of the formats that `#format` accepts**, such as `:csv`, `:json` and `:fixed`, so that an application can check a format held in configuration, or offer a choice of formats, without using the internal `IOStreams::Tabular.registered_formats`.

### Deprecated

Each still works as before, and reports a deprecation warning, see Added.

- **`stream(:none)`.** Use `#raw` to read or write the data as it is stored, see Added, or `#file_name` to read a file that is not named for its format, such as `file_name("data.csv")` for a CSV file named `data.txt`.
- **Setting the encode stream with `option(:encode, ...)`, `option_or_stream(:encode, ...)` or `stream(:encode, ...)`.** Use `#encoding` instead, see Added, which sets the same options, with the same results as `option(:encode, ...)`. `stream(:encode, ...)` still stops the streams being taken from the file name, like any other stream set with `#stream`, while `#encoding` keeps them: so to read or write the data as it is stored, as `stream(:encode, encoding: "BINARY")` does for a file name such as `data.csv.gz`, use `#raw`, and to read a file that is not named for its format, `#file_name`, then `#encoding`.
- **`format:`, `file_name:`, `original_file_name:` and `default_format:` supplied to each call** of `#each`, `#reader`, `#writer`, `#copy_from` or `#copy_to` in the `:array` or `:hash` mode, even when they are nil. They describe the file, so set the format on the path instead with `#format`, so that every reader and writer of the path uses it. A file name supplied to a call only chooses the format, when the path has none, and not the streams, as `#file_name` does, so set the format that it names, such as `format(:json)` for `file_name: "data.json"`, and `default_format:` only applies when the path has no format, so set it only then, such as `path.format(:json) unless path.format`. v3.0 raises `ArgumentError` for them.
- **`allowed_columns:`, `required_columns:` and `skip_unknown:` supplied to `#writer`, or to a copy**, which uses its options to write the target, even when they are nil. They only apply when reading, so a writer ignores them, and for example `copy_from(source, mode: :hash, allowed_columns: ["name"])` copies every column. Describe the columns that are written with `#schema` instead, such as with `fieldsMatch: "subset"`. v3.0 raises `ArgumentError` for them.
- **Options supplied to `#writer` when the stream is a line, row or record writer that is already open**, such as the one that `writer(:line)` yields, handed to `IOStreams.stream`, as in `IOStreams.stream(io).writer(:array, columns: ["name"])`, even when they are nil, other than a nil `delimiter:`, and the settings of such a stream: the streams and encoding that `#stream`, `#option`, `#encoding` or `#file_name` set, and a format set with `#format`, or a schema, other than those of the rows or records written to a line writer, which apply them. It writes with its own settings, so it ignores them: set them where that writer is opened, or remove them. v3.0 raises `ArgumentError` for them.
- **Options supplied to the `:stream` mode**, which is the default of `#reader` and `#writer`, to `#copy_from` and `#copy_to` without a `mode:`, and to a copy with `convert: false`, including `mode:`. Each of them ignores its options, so remove them. v3.0 raises `ArgumentError` for them.
- **The Zip writer's `zip_file_name`**, even when it is nil. Use `entry_file_name`, which also chooses the file to read within a zip file. It is reported when it is set with `#option`, `#stream` or `#option_or_stream`, also on a path whose file name does not include `.zip`, since v3.0 raises `ArgumentError` for it when it is set.
- **An option of `.bz2` that neither its reader nor its writer takes**, such as a misspelled one. BZip2 still ignores it, and logs a warning, as in v2.1, so remove it, since v3.0 raises `ArgumentError` for it. It is reported when it is set, see below. An option of the other direction, such as `block_size` when reading, is still logged, but is not reported as deprecated, since v3.0 accepts it, and ignores it.
- **A file name ending in `.encode`**, which applies the encode stream. File names do not name the encode stream, so set it with `#encoding` instead, after which the file name is not reported, since it adds nothing. v3.0 no longer applies it.
- **`#path=` and `#builder=`.** A path can be used by many objects at once, such as a root path that file names are joined to, so changing it in place changes it for all of them: use `#join` or `#directory`, or `IOStreams.path` with the new name. `#join` and `#directory` return a new path, created with the same arguments, such as the credentials of an SFTP path, but without the streams, options, format and schema set on this one, which `#path=` keeps, so set them again on the new path. `#builder=` takes an internal object: to start again without the streams and options set with `#stream` or `#option`, create the path again with `IOStreams.path`. Neither is public in v3.0.
- **`#io_stream`**, which returns the IO, or other object, supplied to `IOStreams.stream`, or nil for a path. Keep the IO that you supply to `IOStreams.stream` instead, which the stream reads and writes. v3.0 makes it private, so calling it raises `NoMethodError`.
- **Changing a root path in place**, with `#stream`, `#option`, `#option_or_stream`, `#raw`, `#encoding`, `#remove_from_pipeline`, `#file_name`, `#file_name=`, `#format`, `#format=`, `#schema`, `#schema=` or `#create_path=`: the path that `IOStreams.add_root` returns, which is the path supplied to it, if any, and the root itself that `IOStreams.root`, `IOStreams.roots`, `IOStreams.join` without elements, and `IOStreams.path` of the root return. The whole process shares the root, so it changes the root for all of them. Change a copy of it instead, such as `IOStreams.root.dup.stream(:gz)`, or a path joined to it, such as `IOStreams.join("a.csv.gz").option(:gz, level: 9)`, which never has the streams, options, encoding, format or schema of the root, and for a named root, such as `:uploads`, `IOStreams.root(:uploads).dup` or `IOStreams.join("a.csv.gz", root: :uploads)`, which the warning names. v3.0 keeps its own frozen copy of the root, so changing a path no longer changes the root: changing the path that `IOStreams.add_root` returns, which is that copy, raises `FrozenError`, a path supplied to it is not the root, and the others return copies of it.
- **`#move_to` onto an existing directory**, which moves the file into it, as `mv` does, and returns the directory. Supply the file within the directory instead, such as `path.move_to(IOStreams.path("/archive").join(path.basename))`, which moves the file to the same place, and returns the file. v3.0 raises `ArgumentError` for it.
- **A pattern supplied to `#each_child` or `#children` that is not a String**, such as a `Pathname`, which a local path accepts. Supply its String instead, such as `pattern.to_s`. v3.0 raises `ArgumentError` for it.
- **A format other than `:csv` set with `#format` on a spreadsheet**, such as `format(:psv)` on an `.xlsx` path, reported when its lines, rows or records are read. A spreadsheet is read as CSV, one line for each row of its worksheet, so set `format(:csv)`, or no format. v3.0 raises `ArgumentError` for any other format, apart from its new `:text` format. So is reading them in the format that the file name names, without a format set, such as `:psv` for `report.psv.xlsx`, whose rows v3.0 reads as CSV whatever its name: set `format(:csv)`, which reads them as CSV in both versions. A format supplied to each call, which is deprecated itself, see above, reports `format(:csv)` as the format to set on the path of a spreadsheet.
- **`delimiter:` supplied to the rows and records of a spreadsheet, and an encoding set with `#encoding` when they are read.** Its rows are its cells rather than lines of text, so v3.0 raises `ArgumentError` for both: remove them. With a schema, v2.2 reads the text of the cells as UTF-8, as v3.0 does. Its lines, `each(:line)`, still take both.
- **A method of the stream that a reader block receives in the `:stream` mode, other than those of an IO that read, for `.gz`, `.zip`, `.bz2` or `.enc`, or for PGP within another stream or from an IO that is not a local file**, such as `#rewind`, `#pos`, `#lineno`, `#getc`, `#size` or `#path` of a `Zlib::GzipReader`, and its `Enumerable` methods, such as `#map`. Read the stream with `#read`, `#readpartial`, `#gets`, `#readline`, `#readlines`, `#each_line`, `#each` and `#eof?`, or read its lines with `each(:line)`, open the reader again to read it from the start, or where the stream must be a `File`, copy the data into a local file first, such as with `IOStreams.temp_file` and `#copy_to`, and read that file. Only the calls that the application makes itself are reported, including through a `SimpleDelegator`, `DelegateClass` or `Forwardable` that wraps the stream, not those of IOStreams, of the gem whose reader it is, or of a library that the application hands the stream to, such as `CSV.new(io)`. v3.0 supplies a stream of its own, which raises `NoMethodError` for them. PGP with `verify_first: true` is not reported, since both versions yield the `File` that gpg decrypts the data into.
- **A method of the `File` that a reader block receives for an S3 or HTTP(S) path without streams, or read with `#raw`, other than those of an IO that read**, such as `#rewind`, `#pos`, `#size` or `#path`. Read it with those, open the reader again to read it from the start, or where it must be a `File`, copy the object into a local file first, such as with `IOStreams.temp_file` and `copy_to(temp, convert: false)`, and read that file. v3.0 reads the object as the block reads it, with an IO that is not a `File`, which raises `NoMethodError` for them. An S3 path with the `range` or `part_number` option is not reported, since v3.0 still reads it from a temp `File`.
- **A method of the IO that a writer block receives in the `:stream` mode when writing PGP, other than those of an IO that write**, `#write`, `#<<`, `#print`, `#puts` and `#printf`, and `#flush`, such as `#fileno` or `#sync=`. Write to it with those, or where it must be an IO, write a local file first, such as with `IOStreams.temp_file`, and copy it with `#copy_to`. v3.0 supplies a stream of its own, which raises `NoMethodError` for the others.
- **A method of the `File` that a writer block receives for an S3 path without streams, other than those of an IO that write**, `#write`, `#<<`, `#print`, `#puts` and `#printf`, and `#flush`, such as `#path`, `#pos`, `#size` or `#rewind`. Write to it with those, or where it must be a `File`, write a local file first, such as with `IOStreams.temp_file`, and copy it to the S3 path with `#copy_to`. v3.0 uploads the object as the block writes it, with an IO that is not a `File`, which raises `NoMethodError` for them. An S3 path with an option that describes the whole object, such as `content_md5`, or a checksum of its data, is not reported, since v3.0 still writes it into a temp `File`.
- **`#encoding` and `#cleaner` of the stream that a reader or writer block receives when an encoding is set**, such as with `#encoding`. Use the settings of the path instead, which return what was set in both versions: `path.encoding`, or `Encoding.find(path.encoding)` for the `Encoding` that the stream returns, and `path.setting(:encode)[:cleaner]`. v3.0 removes them from the stream, so calling them raises `NoMethodError`.
- **`#format_options`, and `format_options:` supplied to each call.** Use `#schema`, see Added, which gives the `width` of each field of a fixed width file. `#format_options` still reads and writes the file with its layout, as before, and a schema with a layout raises `ArgumentError`. `IOStreams::Schema.from_layout` returns the schema of a layout: convert each layout with it once, and save the schema that it returns, such as in a JSON file, rather than call it each time, since v3.0 removes it, with `#format_options`. See [Moving a layout to a schema](https://iostreams.reidmorrison.com/upgrading#moving-a-layout-to-a-schema).
- **`columns:`, `allowed_columns:`, `required_columns:` and `skip_unknown:`, and `cleanse_header:`.** A schema describes the columns of the file on its path instead, see Added: its fields are the columns, in order, and with `header: false` the columns of a file without a header row, `fieldsMatch` says which other columns the file can have, and `constraints: {required: true}` which fields it must have. They still work without a schema, and report a deprecation warning, even when they are nil, since v3.0 raises `ArgumentError` for them whatever their value. With a schema, they raise `ArgumentError` instead, unless they are nil, apart from `cleanse_header:`, which raises even when it is nil, see Added: a nil one, and `skip_unknown:`, which a schema accepts, have no effect, and report a deprecation warning. Supplied to `IOStreams::Tabular`, as Rocket Job 7.0 does, they report nothing. `IOStreams.enforce_column_restrictions=` still applies to them, and is deprecated too, see below. See [Moving the column options to a schema](https://iostreams.reidmorrison.com/upgrading#moving-the-column-options-to-a-schema).
- **`embedded_within:` when reading rows and records.** The format of the file splits the lines of its rows and records, since its parser must agree with where they are split, so set the format with `#format` instead, such as `format(:psv)` for values that are not quoted. It is still the way to choose the lines that `each(:line)` returns.
- **An option that neither the reader nor the writer of a stream takes, set with `#option`, `#stream` or `#option_or_stream`**, such as a misspelled one, also when the file name does not include the stream, such as `IOStreams.path("data.csv").option(:pgp, recipent: "partner@example.org")`, which is ignored, while a `.pgp` file raises `ArgumentError` for it when it is read or written. Correct or remove it: v3.0 raises `ArgumentError` for it when it is set, so that a misspelled option is reported wherever the code runs. An option of the other direction, such as `compress:` of `.enc`, which only applies when writing, is not reported, since v3.0 accepts it, and ignores it, nor is an option of the writer of `.xlsx` and `.xlsm` that v3.0 adds, such as `sheet_name:`, or one of a stream whose reader or writer does not declare its options, as one that an application registers need not.
- **A url part or S3 argument that a path cannot use, and ignores**, which is reported when the path is created, since v3.0 raises `ArgumentError` for it then: an S3 url with a fragment, which an unencoded `#` starts, such as `s3://bucket/a#b.csv`, which reads the key `a`, so percent-encode a `#` in a key as `%23`; an S3 url with a port, such as `s3://bucket:9000/a.csv`, so supply the endpoint of a service that implements the S3 API with `client: {endpoint: "https://host:9000"}`; an S3 url with a user name or password, so supply the credentials with `access_key_id:` and `secret_access_key:`; an S3 url without a bucket, such as `s3:///a.csv`; an SFTP url with a query, such as `sftp://host/a.csv?IdentityFile=/tmp/key`, whose ssh options are ignored, so supply them with `ssh_options:`, and percent-encode a `?` in a name as `%3F`; an SFTP url with a fragment, so percent-encode a `#` in a name as `%23`; an SFTP or HTTP url without a host, such as `sftp:///a.csv`; and `region:`, `access_key_id:` or `secret_access_key:` supplied with an `Aws::S3::Client` as `client:`, which has its own, so supply them to `Aws::S3::Client.new`, or supply `client:` as a Hash of its options.
- **An option of an S3 path that no S3 request takes, or that the path sets itself**, supplied as an option or in the query of its url, such as a misspelled `acll: "public-read"`, which the AWS SDK raises for once the path is used, or `key:` or `bucket:`, which the path overrides. It is reported when the path is created, since v3.0 raises `ArgumentError` for it then, so correct or remove it, and percent-encode a `?` in a key as `%3F`, such as `s3://bucket/data/file%3F.csv`. The options of the S3 requests that a path makes, such as `acl:` or `request_payer:`, report nothing.
- **`IOStreams.enforce_column_restrictions=` and `IOStreams.enforce_column_restrictions?`.** The setting only applies to the column options, `allowed_columns:`, `required_columns:` and `skip_unknown:`, which are deprecated, see above, so describe the columns of the file with `#schema` instead, whose `fieldsMatch` and `constraints` apply to every input, including the keys of each JSON record, and then remove it. It still applies to the column options, so keep it until they are replaced with a schema. v3.0 removes both methods, with the column options.
- **The methods of a Struct on the values of `IOStreams.extensions`, other than `reader_class` and `writer_class`.** IOStreams 3.0 returns the format registered for each built-in extension, such as `IOStreams::Gzip` for `:gz`, which answers `reader_class` and `writer_class`, but none of the other methods of a Struct, such as `to_a`, `to_h`, `[]` or `each`, which report a deprecation warning for a built-in extension, as do the methods of `Enumerable`, so use `reader_class` and `writer_class` instead. The setters of every registered extension, `reader_class=`, `writer_class=` and `[]=`, report one too, since they change the registered extension for the whole process, which v3.0 freezes, so register it again with `IOStreams.register_extension` instead. They also report one once the extension is no longer registered, such as the one that `IOStreams.deregister_extension` returns, since v3.0 raises for them there too. An extension registered with `IOStreams.register_extension` is still a Struct in v3.0, so its other methods report nothing, nor do `==`, `inspect` and `pp` of any extension.
- **`IOStreams.register_extension(:encode, ...)` and `IOStreams.deregister_extension(:encode)`**, in any case. IOStreams 3.0 builds in the encode stream, which converts the text that the application reads or writes, rather than the data of a file format, so it raises `ArgumentError` for registering `:encode`, in any case, and its `deregister_extension(:encode)` returns nil, and leaves the encode stream in place. To read or write with a reader and writer of your own, register them under another name instead, and apply them with `#stream`, and set the encoding of the text with `#encoding`. Deregistering it still removes it, after which `#encoding` raises `ArgumentError`, so remove the call: v3.0 applies the encode stream only where `#encoding` sets it.
- **`IOStreams.register_extension(:none, ...)`**, in any case. IOStreams 3.0 reserves `:none`, which `stream(:none)` took to apply no streams, and raises `ArgumentError` for it, so register the stream under another name instead.
- **A name that ends with a line break, such as `"xz\n"`, supplied to `IOStreams.register_extension` or `IOStreams.deregister_extension`.** Their check of the name accepts it, while IOStreams 3.0 raises `ArgumentError` for it, so remove the line break.
- **A name that is not in lower case, such as `:XZ`, supplied to `IOStreams.register_extension` or `IOStreams.deregister_extension`.** IOStreams 3.0 registers and deregisters an extension in lower case, as `:xz`, which matches the file names that end in `.xz`, in any case, where `:XZ` matched none, since the extensions of a file name are compared in lower case, and `IOStreams.extensions[:XZ]` is then nil, so use `:xz` instead.
- **Ruby 3.2.** IOStreams 3.0 requires Ruby 3.3 or later, so upgrade Ruby: v3.0 cannot be installed on Ruby 3.2. It is reported once, as IOStreams is loaded, at the line of the application that loaded it, such as its `Bundler.require`, so only while deprecation warnings are on as IOStreams is loaded, such as with `RUBYOPT=-W:deprecated`, and not in a test run that loads its gems before Minitest turns them on, as a Rails application's does.
- **`IOStreams::Pgp.export(email: nil)` without a `key_id:`, and `IOStreams::Pgp.set_trust` without an `email:` or `key_id:`**, which raise `IOStreams::Pgp::Failure` from gpg. v3.0 raises `ArgumentError` for them instead, so supply the email or key id of the key.
- **The rows and records of a file named `.text`, such as `ids.text`, without `#format`**, which are read and written as CSV, or in the format of an extension before `.text`, such as JSON for `people.json.text`. v3.0 reads and writes them in its new `:text` format, as the text of each line, so set the format on the path, such as `format(:csv)`. Its lines, and the rows of a spreadsheet, which v3.0 reads as CSV whatever its name, are not reported.
- **`each(:array)` and `reader(:array)` of a file whose rows are records, such as JSON without a schema**, which yield each record as a Hash. v3.0 yields each row as an Array, after a header row of the keys of the first record, so read the records with `each(:hash)`, or set a schema, with which v2.2 reads the rows as v3.0 does.
- **Records read without a schema from a header row whose columns are the same key**, such as `a,a,b`, or `A` and `a`, which are cleansed to the same key, by `each(:hash)`, `reader(:hash)` or a copy in the `:hash` mode, and rows written to a format whose rows are records, such as JSON, under an `IOStreams::Row::HeaderRow` whose columns are the same key. Each record holds the value of only the last of them, as before, without an error, while v3.0 raises `IOStreams::Errors::InvalidHeader` for them, so rename the columns, or read the rows with `each(:array)`, which holds every column. It is reported once, before the first record.
- **A copy without a `mode:` between two formats**, by `#copy_from` or `#copy_to`, such as `people.csv` into `people.json` or `people.psv`, which copies the text of the source as it is, such as CSV text into a file named `.json`. v3.0 converts the rows of the source into the format of the target, as the `:array` mode does, so supply `mode: :array` to convert the rows, or `mode: :hash` when either one is JSON, whose rows are records, which convert them in both versions, or `mode: :line` to copy the text as it is in both. A source or target whose format is not known, such as an IO without a file name or a `.txt` file, one read or written with `#raw`, a file that v3.0 reads in its `:text` format, such as `ids.text`, a source and target of the same format, and a spreadsheet copied to CSV, whose text is CSV, are copied as they are in both versions, so they are not reported.
- **The rows and records of a spreadsheet read without a type for each column**, by `#each`, `#reader` or a copy in the `:array` or `:hash` mode, without a schema, or with a field of type `any`, or with `extraColumns: "keep"`, which read the text of each cell, such as `"1001.0"`. v3.0 reads the value of each cell as Excel typed it, such as the `Float` `1001.0`, a `Date` or `true`, so give each column that is read a type with `#schema`, such as `{name: "id", type: "integer"}`, which reads `1001` in both, or `{name: "zip", type: "string"}` for its text. Its lines, and its data, are not reported.
- **A `Time` or `DateTime` that is not at midnight, by its own clock, converted by a `date` field of a schema**, such as `Time.now` written to a date column, whose date is written, dropping its time of day. v3.0 raises `IOStreams::Errors::InvalidValue` for it rather than lose its time of day, while it takes one at midnight as its date, so convert it to a `Date` in the time zone that it belongs to, such as with `#to_date`, or give the field the type `datetime`. It is reported once for each field.
- **An SFTP or HTTP(S) url without a path, such as `sftp://host` or `https://host?a=1`**, whose `#to_s` is the url as supplied, and whose `#path` is empty, and which SFTP `#each_child` lists the login directory for. v3.0 adds a `/` to it, such as `sftp://host/`, the root directory, so supply the url with the `/`, which v2.2 reads the same way. An allowed path, which is the same location either way, is not reported.
- **Joining a name that starts with `/` to an S3 bucket**, such as `IOStreams.path("s3://bucket").join("/exports/a.csv")`, or `IOStreams.join` with the root `s3://bucket`, which gives the key `/exports/a.csv`. v3.0 joins it as the key `exports/a.csv`, so remove the leading `/`, or name an object whose key starts with `/` in its url, such as `IOStreams.path("s3://bucket//exports/a.csv")`.
- **A local file name of `~`, or starting with `~/`, such as `~/data/a.csv`**, which is within a directory called `~` in the current directory. v3.0 reads it within the home directory, so expand it with `File.expand_path` for the home directory, or start it with `./~/` for the directory called `~`. A name such as `~user/a.csv`, or `~/a.csv` joined to a directory, is not reported.
- **A `file://` url, such as `file:///data/a.csv` or `file://~/a.csv`**, which is a file name relative to the current directory, within a directory called `file:`. v3.0 reads it as the local file that it names, such as `/data/a.csv`, or within the home directory for `file://~/a.csv`, so supply the name of the file instead, such as `/data/a.csv`, or `File.expand_path("~/a.csv")` for the home directory.
- **A `Pathname` supplied to `IOStreams.new`, `#copy_from`, `#copy_to`, `#move_to` or `IOStreams.stream`**, which read and write it as an IO, as the data is stored. v3.0 takes it as the name of a file, applying the streams that its file name implies, as `IOStreams.path(pathname)` does, and `IOStreams.stream` raises `ArgumentError` for it, so supply `pathname.to_s`, or `IOStreams.path(pathname)`, and call `#raw` on the path to read or write the data as it is stored.
- **Reading or writing the path of `IOStreams.temp_file` without `#raw`, when its extension names streams, such as `.csv.gz`**, which reads and writes the data as it is stored. v3.0 applies the streams of its extension, so call `#raw` on the path to keep reading and writing the data as it is stored.
- **An option set for another extension of the format of an extension in the file name**, such as `option(:pgp, ...)` for a `.gpg` file, `option(:gz, ...)` for `.gzip`, or `option(:xlsx, ...)` for `.xlsm`, which is ignored. v3.0 applies the options of a format to each of its extensions, so set them for the extension in the file name, such as `option(:gpg, ...)`, which take precedence over the others in v3.0.

### Changed

- **A failed copy no longer deletes a target that it did not write.** `#copy_from`, `#copy_to` and `#move_to` opened the target before the source, and deleted the target whenever the copy raised, so a copy from a source that does not exist, or with a mode that a copy does not convert with, deleted an existing target that it never wrote, and a failed copy to S3 deleted the existing object. The source is now opened first, as in v3.0, and an error raised before the target is opened, such as for a mode that a copy does not convert with, a schema file that does not exist, or a deprecation warning that the application's `Warning.warn` raises, leaves the target as it was. A copy that fails part way still leaves no part of the file: a local file is removed, as for any write that fails, and an S3 or SFTP file is only uploaded once the copy has written all of it, so an existing S3 object is kept. A mode that a copy does not convert with, such as `:stream`, now raises `ArgumentError` before the source or the target is opened, with a message that starts with v2.1's, `Invalid mode: :stream`, and then lists the modes. See [When a copy fails](https://iostreams.reidmorrison.com/copy_files#when-a-copy-fails).

### Fixed

- **`read` with a length, on the stream that a reader block receives with `#encoding` set, returns a String of its own**, rather than the buffer that the encode stream reads into, which the next read wrote over, so that `[io.read(3), io.read(3)]` returned the second part twice for a plain file, and with this release's reading of a `.bz2` file.
- **The warning that BZip2 logs for an option of the other direction**, such as `block_size:` when reading, said that v3.0 raises `ArgumentError` for it, which it does not: v3.0 accepts it, and ignores it. It now says that the option only applies in the other direction. The warning for an option that neither its reader nor its writer takes still says that v3.0 raises `ArgumentError` for it. Both name the stream as the path set it, such as the name that an application registers the BZip2 reader and writer under, rather than always `:bz2`.
- **`#inspect` shows the full name of a path**, see `#display_name`, such as `#<IOStreams::Paths::S3:s3://bucket/a.csv pipeline={}>`, without any user name, password or query of an SFTP or HTTP url. Previously it showed only `#path`, such as `a.csv`, so paths in different buckets or on different hosts looked the same. The warning logged when `#each_child` skips a child outside the allowed paths also no longer includes the password of an SFTP or HTTP url.
- **A copy of a path or stream has its own streams, options and encoding.** Changing a copy made with `dup`, such as with `#option`, `#encoding` or `#raw`, no longer changes the path that it was copied from, and `#copy_from` and `#copy_to` with `convert: false`, and `#move_to`, no longer change the streams of the source or the target. In v2.1, once the settings of a path had been read, such as with `#pipeline`, a copy with `convert: false` left it reading and writing the data as it is stored. A copy with `convert: false` from a source with options set with `#option` now copies it, where v2.1 raised `ArgumentError`.
- **`copy_from` without a `mode:` copies a source with an encoding**, such as `target.copy_from(IOStreams.path("data.csv").encoding("UTF-8"))`, rather than raising `ArgumentError`, since the reader of the encoding now reads into the buffer that `IO.copy_stream` supplies, as `IO#read` does.
- **`#each_child` and `#children` of a local path list no paths when no file matches a pattern that is a `Pathname`**, such as `children(Pathname.new("*.csv"))`, rather than raising `NoMethodError`, as they did in v2.1 unless `case_sensitive: true` was supplied.
- **On JRuby, `copy_from` without a `mode:` converts the text that the source reads into the encoding of the target**, such as one set with `encoding("ISO-8859-1")`, as it does on MRI. JRuby's `IO.copy_stream` writes the text as binary, see [jruby/jruby#9881](https://github.com/jruby/jruby/issues/9881), which the target took as text already in its encoding.
- **On JRuby, a path keeps the bytes of a name that is not valid UTF-8**, such as that of a file named in Latin-1, which SFTP lists as bytes, as it does on MRI, so that the path still names the file: `#join`, `IOStreams.path` of several names, `#directory`, `#basename`, `#dirname`, `#extension`, the format and streams that the name gives, and the paths that `#each_child` lists. JRuby's `File.join`, `File.dirname`, `File.extname` and `File.basename` change such a name, see [jruby/jruby#9880](https://github.com/jruby/jruby/issues/9880), so IOStreams joins and splits the names of a path by their bytes where they do. JRuby's file system calls still cannot write or list a local file of such a name.
- **Lines, rows and records read with `#encoding` through a `.bz2` file, or on JRuby a `.gz` or `.enc` file, are text in that encoding**, such as the lines of a Latin-1 `data.csv.gz` read with `encoding("ISO-8859-1")`, as they are through a plain file, rather than raising `Encoding::UndefinedConversionError` for each character that is not ASCII. So is a copy without a `mode:` from such a file. The encode stream reads into a buffer of its encoding, whose bytes are then the text, as `IO#read` keeps the encoding of the buffer that it is supplied, but `Bzip2::FFI::Reader` makes the buffer binary, and JRuby's `Zlib::GzipReader`, through which a compressed `.enc` file is read too, takes no buffer, so the encode stream converted their bytes from binary. Reading the whole of a file with `#read`, or with `read` on the stream that a reader block receives, takes its binary data as text in that encoding too when it is valid in it, such as a Latin-1 `data.csv`, while data that is not valid in it, and `replace:`, are still converted as before. On MRI the whole of a `.gz` or `.enc` file is still converted from `Encoding.default_external`.

## [2.1.0] - 2026-10-04

### Breaking

- **`IOStreams::Pgp.delete_keys` requires an `email:` or `key_id:`.** Calling it with neither now raises `ArgumentError`. Previously, on GnuPG 2.1 and later, it deleted every key in the keyring (and with `private: true`, every secret key). To delete several keys, call it once per email or key id, for example for each key returned by `IOStreams::Pgp.list_keys`. This is the only breaking change in this release, since deleting the keyring cannot be undone.

### Deprecated

These changes would break existing code, so they are postponed to v3.0. Each one logs a warning via `IOStreams.logger` when it would change the result.

- **`allowed_columns`, `required_columns` and `skip_unknown` will apply to every input when reading records.** They are only applied to a header row read from the file, and only when `cleanse_header` is true, so they are ignored for JSON and `:hash` input, when `columns:` is supplied, and with `cleanse_header: false`. Since the format is usually inferred from the file name, renaming an upload from `.csv` to `.json` bypasses the allow list. Set `IOStreams.enforce_column_restrictions = true` to apply them to every input now. JSON keys are then cleansed like a header row (for example `"Name"` becomes `"name"`), unknown keys are skipped or raise `IOStreams::Errors::InvalidHeader`, and a record missing a required column raises `IOStreams::Errors::InvalidHeader`.
- **BZip2 options will be strict.** The BZip2 reader and writer ignore any option that `bzip2-ffi` does not use, and now log a warning. In v3.0 an option that neither the reader nor the writer takes will raise `ArgumentError`, like every other stream, while one of the other direction is accepted, and ignored. They accept `autoclose`, `first_only` and `small` when reading, and `autoclose`, `block_size` and `work_factor` when writing.
- **`IOStreams::Pgp.export(email: nil)` without a `key_id:` will raise `ArgumentError`** instead of `IOStreams::Pgp::Failure`.

### Added

- **Allowed paths** restrict IOStreams to accessing only paths within the supplied paths, for example `IOStreams.add_allowed_path("/var/data/uploads")` in an initializer. Once any allowed path is added, reading, writing, listing, deleting or otherwise accessing any other path raises `IOStreams::Errors::AccessDenied`, so an untrusted file name cannot be used to access other files. Local file names are compared by their real path, so `..` and symbolic links cannot be used to leave an allowed path. S3 paths must be in the same bucket, and keys containing `.` or `..` segments are denied since some services that implement the S3 API resolve them. SFTP and HTTP paths must have the same host and port (and scheme for HTTP), with `.` and `..` resolved as the server resolves them, and an HTTP redirect outside the allowed paths is also denied. `#each_child` skips children outside the allowed paths, and temp files from `IOStreams.temp_file` are always accessible. Also adds `IOStreams.delete_allowed_path`, `IOStreams.allowed_paths` and `IOStreams.allowed_path?`. Nothing changes until an allowed path is added. Paths from a scheme registered with `IOStreams.register_scheme` are denied once allowed paths are added, unless their path class implements the private method `#allowed_location`.
- The PGP reader accepts a `verify_first` option, for example `option(:pgp, passphrase: "secret", verify_first: true)`. It decrypts the whole file into a temporary file that only the current user can read, and only passes the contents to the block once gpg has checked the file's integrity and signature. By default the contents are passed to the block as they are decrypted, before those checks complete, which is now documented.
- `IOStreams.enforce_column_restrictions=` applies `allowed_columns`, `required_columns` and `skip_unknown` to every input when reading records, including JSON records, supplied `columns:` and `cleanse_header: false`. It defaults to false, and will default to true in v3.0. See Deprecated above.
- `IOStreams::Pgp.export` accepts `key_id:` as an alternative to `email:`.
- The GZip writer accepts a `level` option to set the compression level, for example `option(:gz, level: 9)`. Previously any option raised `ArgumentError`.

### Changed

- The `ArgumentError` for an option supplied to a stream now says what is wrong. When the option only applies in the other direction, for example `option(:enc, compress: false)` when reading, the message names the direction it belongs to and suggests configuring a separate path for reading. Otherwise it lists the valid options. Previously the error was Ruby's `unknown keyword`, raised from inside the gem that implements the stream. See [#38](https://github.com/reidmorrison/iostreams/issues/38).

### Security

- PGP: the writer's `import_and_trust_key` option now encrypts to the imported key's fingerprint, on GnuPG 2.1 and later. Previously it encrypted to the key's email address, which gpg looks up in the keyring, so another key with the same email address could be used instead. When a key has several user ids, `import_and_trust` now also trusts the key by its fingerprint instead of looking up its last email address.
- SFTP: a `username:` starting with `-` could be read by the `sftp` executable as an option, for example `-D` to run a local command. The destination is now preceded by `--`, and usernames that start with `-` or contain control characters raise `ArgumentError`.
- PGP: email addresses and key ids are now preceded by `--` when passed to `gpg`, so a value such as `--comment=x@example.com` can no longer be read as an option (which matched every key in the keyring).
- PGP: `set_trust(key_id:)` raises `ArgumentError` unless the key id is only hexadecimal digits. It is written into the input of `gpg --import-ownertrust`, where a newline could add trust lines for other keys, for example to give an attacker's key ultimate trust.
- PGP: the signer passphrase and the `export(passphrase:)` passphrase are now supplied to `gpg` on a file descriptor instead of the command line, so they are no longer visible in the process list.
- Internal temp files, which can hold decrypted data such as the plaintext of a `.zip.pgp` file, are now created with mode `0600`, and a new name is chosen rather than reuse an existing file or link.
- S3 and SFTP `#each_child` no longer reparse remote file names as URLs, so a name containing `?`, `+` or `%` can no longer change the child path or add S3 request parameters.
- SFTP `#each_child` now requires a known host key, matching the `sftp` executable's `StrictHostKeyChecking=yes`, instead of trusting a host key the first time it is seen.
- Credentials are no longer included in HTTP error messages, in the `sftp` output included in SFTP errors, or in the passphrase options displayed by `Path#inspect`.
- Removed an unused line that merged the SFTP URL query string into the ssh options. It currently had no effect, but would have allowed options such as `?ProxyCommand=...` to run commands if it were ever fixed.
- Reading a CSV file with an unbalanced quote no longer takes quadratic time.
- Documented that a username and password supplied in an HTTP or SFTP url are returned by `#to_s`, and recommended supplying them with the `username:` and `password:` arguments instead.
- Documented that an S3 URL query string is added to the S3 request parameters, and that untrusted file names should be added with `#join` rather than interpolated into the URL.

### Fixed

- S3 `#each_child` returns children that use the same client as the path, so they keep its credentials and region. Previously each child created a client from the default AWS configuration.
- `Path#join` and `IOStreams.join` only return an element unchanged when it is the path itself or is inside it. Previously any element that merely started with the same characters was returned as-is, so `IOStreams.path("s3://bucket/reports").join("reports_2024.csv")` gave `s3://bucket/reports_2024.csv` instead of `s3://bucket/reports/reports_2024.csv`, and with a root of `/data/uploads`, `join("/data/uploads_other/secret.csv")` escaped the root. Elements containing `..` are still joined as supplied.
- SFTP `#each_child` supports the `HostKey`, `IdentityKey`, `IdentityFile`, `UserKnownHostsFile`, `StrictHostKeyChecking`, `ConnectTimeout`, `ServerAliveInterval`, `ServerAliveCountMax` and `LogLevel` ssh options, using them the same way as reading and writing. Previously supplying any `ssh_options` made it raise `ArgumentError: invalid option(s)` from net-ssh. Any other ssh option now raises an `ArgumentError` that lists the supported options. It also uses only the password when one is supplied, otherwise only public keys, and never prompts for input, like reading and writing.
- SFTP `#each_child` lists the files in the path's directory. Previously it ignored the path and listed the login directory, returning children with paths relative to the root directory, so `IOStreams.path("sftp://host/data/in").each_child("*.csv")` listed `~/*.csv` as `/a.csv`. A url without a path, such as `sftp://host`, still lists the login directory. Children also keep the url's port, instead of using port 22.
- SFTP reading and writing without a password, for example with `IdentityFile`, no longer requires the `sshpass` program, as documented. Previously `sftp` was always run via `sshpass`, and every download waited 7 seconds (`before_password_wait_seconds` and `sshpass_wait_seconds`) for a password prompt, even without a password.
- When reading lines, newlines within quoted values are kept within the line when the tabular format quotes its values, such as CSV. Previously this depended on whether the file name contained `.csv`, so `.format(:psv)` on a `.csv` file still joined quoted lines, raising "Unbalanced delimited field" for a value such as `O"neil`, and `.format(:csv)` on a stream without a file name split quoted values at their newlines. Pass `embedded_within: nil` to disable it.
- When writing PSV or fixed width files, line breaks within a value are now replaced with a space. Previously a value such as `"Jack\nFORGED"` wrote a separate record. PSV already replaced `|` with `:` for the same reason.

## [2.0.0] - 2026-06-19

### Breaking

- Ruby 3.2 is now the minimum supported version. Older Rubies are no longer tested or supported.
- Removed the deprecated pre-v1.6 API mix-in (`lib/io_streams/deprecated.rb` is no longer loaded). Code still relying on the deprecated methods must migrate to the current `IOStreams.path` / `IOStreams.stream` API.
- **Zip writing now uses the `zip_kit` gem instead of the retired `zip_tricks`.** `zip_tricks` has been retired by its author in favor of `zip_kit`. Applications that **write** Zip files must replace `gem "zip_tricks"` with `gem "zip_kit"` in their Gemfile (the zip writer is an optional soft dependency that you declare yourself). The IOStreams API and streaming behavior are unchanged. Reading Zip files is unaffected (still `rubyzip`, or the built-in Java support on JRuby).
- Removed the deprecated `compression:` option from the PGP writer. Use `compress:` instead (available since v1.11.0).
- `IOStreams::Pgp.fingerprint` is now a private method. Identify keys by `key_id` via the public `IOStreams::Pgp.list_keys` / `IOStreams::Pgp.key_info` instead.
- Removed `IOStreams::Pgp.logger` and `IOStreams::Pgp.logger=`. Logging is now configured centrally via `IOStreams.logger` / `IOStreams.logger=`, which the entire library (including PGP and SFTP) uses. Replace `IOStreams::Pgp.logger = my_logger` with `IOStreams.logger = my_logger`.

### Added

- `IOStreams.logger` / `IOStreams.logger=` provide a single logging configuration point for the entire library. [Semantic Logger](https://logger.reidmorrison.com) is detected automatically when loaded; otherwise assign any standard logger, or set it to `nil` to disable logging.
- Gem metadata links (bug tracker, changelog, documentation, source code) added to the gemspec.
- `csv` is now declared as a runtime dependency. It was a Ruby default gem through 3.3 but became a bundled gem in 3.4, so it must be declared to remain loadable under Bundler.
- SimpleCov-based test coverage with substantially expanded tests across the suite.
- `IOStreams::Pgp.generate_key` now supports Elliptic Curve keys and passphrase-less key generation. New `key_curve`, `key_usage`, `subkey_curve`, `subkey_usage`, and `creation_date` options are accepted, and passing `passphrase: nil` generates an unprotected key. These features require GnuPG 2.1 or later; on older versions the new options raise a clear error while existing RSA-with-passphrase generation is unchanged.
- `IOStreams::Pgp::Reader` now accepts an `ignore_mdc_error:` option (default `false`). When enabled it passes `--ignore-mdc-error` to GnuPG so files lacking MDC (Modification Detection Code) integrity protection can be decrypted instead of failing with `gpg: decryption forced to fail!`. Some legacy/enterprise systems still produce such files. Only enable for files from a trusted source, since without MDC the decrypted contents are not protected against tampering.

### Security

- Hardened the HTTP path against Server-Side Request Forgery (SSRF).
- PGP security improvements, including clearer trust-level handling.

### Changed

- Fixed frozen string literal warnings and removed dead code.
- RuboCop adopted across the codebase (including `rubocop-minitest` and `rubocop-rake`), with a generated `.rubocop_todo.yml`.
- Documentation updates throughout.

## [1.11.0] - 2025-09-30

### Added

- Support for GnuPG v2.4.7.

### Changed

- Migrated PGP option from `:compression` to `:compress`.
- Declared the `csv` gem as a dependency for Ruby 3+.
- Dropped EOL Ruby versions from CI and updated CI actions; RubyGems sources now use HTTPS.

### Fixed

- Case-insensitive file matching for cross-platform CI compatibility.

## [1.10.3] - 2021-10-27

### Fixed

- Zip writer now returns the result of the block rather than the number of bytes compressed.

## [1.10.2] - 2021-10-25

### Changed

- Removed support for `#each` without a block (reverts the v1.10.0 behavior).
- Support string keys and types.

### Fixed

- PGP writer now returns the result of the block rather than the bytes copied.

## [1.10.1] - 2021-08-30

### Fixed

- Critical: do not signal EOF when the expected block size differs.

## [1.10.0] - 2021-08-23

### Added

- `#each` and `#each_child` return an Enumerator when no block is supplied.

## [1.9.0] - 2021-08-17

### Added

- `#remove_from_pipeline`.

## [1.8.0] - 2021-07-22

### Fixed

- Use of `nil` to identify rejected columns caused UI issues.

## [1.7.0] - 2021-06-23

### Added

- SFTP option to supply the host key explicitly, plus host-key tests.

### Changed

- Lazily load the S3 client, since constructing it can take a couple of seconds.

## [1.6.2] - 2021-05-04

### Fixed

- Give the remote SFTP server time to become ready to accept the password.

### Changed

- Updated links after the repository move.

## [1.6.1] - 2021-04-29

### Added

- Support for GnuPG v2.3.

### Fixed

- Return the key id when an email is not present for `import_and_trust`.

## [1.6.0] - 2021-03-08

### Removed

- Removed the deprecated API (initial deprecation pass).

### Added

- Allow a path to infer `#format` and to set it.

### Fixed

- AWS S3 files larger than 5 GB cannot be copied directly; handled accordingly.
- Handle missing delimiters in large files.

### Changed

- Make the Tabular default format an argument.
- Migrated CI to GitHub Actions.

## [1.5.1] - 2020-09-29

### Fixed

- Fixed extraneous arguments.

## [1.5.0] - 2020-09-10

### Added

- Support a "remainder" column as the last column with fixed-width parsing.

## [1.4.0] - 2020-09-04

### Changed

- Replaced `rbzip2` with `bzip2-ffi`.

## [1.3.3] - 2020-09-01

### Added

- Options for multipart S3 file uploads.

## [1.3.2] - 2020-08-31

### Added

- Support for Ruby 2.3.

### Changed

- Improved performance when handling thousands of CSV columns.

## [1.3.1] - 2020-07-16

### Fixed

- Fixed format does not use a header line.

## [1.3.0] - 2020-07-13

### Added

- Support parameters on HTTP GET.
- Usage of `IOStreams::Pgp` with keys that don't have an email address.

### Changed

- Switched to Amazing Print.
- Improved fixed-format handling.

### Fixed

- Ruby 2.7 warnings.

## [1.2.1] - 2020-05-19

### Fixed

- Consistent use of `original_file_name`.
- JSON format auto-detection.

## [1.2.0] - 2020-04-29

### Added

- Support encrypting a PGP file for multiple recipients.
- Backward-compatible deprecated `Pgp.has_key?`.

## [1.1.1] - 2020-04-04

### Added

- Support for gpg v2.2.19.

## [1.1.0] - 2020-02-24

### Added

- Override the temp file directory; create the supplied temp dir if not present.

### Fixed

- Matcher was incorrectly matching files in subdirectories.

## [1.0.0] - 2020-01-14

Major refactor that reduced the public API footprint to the `IOStreams` module plus the `Stream`/`Path` objects it returns.

### Added

- URI scheme-based `Path` subclasses for local file, S3, SFTP, and HTTP(S).
- `#move`, `#relative?`, and `#absolute?`.
- SFTP support, including key-based authentication (`IdentityKey`) and the Linux `sftp` executable.
- PGP streaming support via temp files.

### Changed

- Renamed the internal `Streams` pipeline builder to `Builder`.
- Use `:array` and `:hash` instead of `array`/`record`.
- Switched to the `zip_tricks` gem to read zip files.
- Moved deprecated methods into a separate mix-in.

## [0.20.3] - 2019-09-17

### Fixed

- File write error-recovery code.

## [0.20.2] - 2019-09-17

### Added

- Specify the entry name within a zip file to read.

## [0.20.1] - 2019-08-24

### Fixed

- New names for `path` and `root`.

## [0.20.0] - 2019-08-23

### Added

- PGP streaming support via temp files; next iteration of path support.

## [0.19.0] - 2019-08-22

### Added

- HTTP(S) file reader.

### Fixed

- Number-of-args issue for zip files.

## [0.18.0] - 2019-08-15

### Changed

- When writing files, create the path and clean up incomplete file writes.

## [0.17.3] - 2019-07-22

### Fixed

- Use binmode with Tempfiles.

## [0.17.2] - 2019-07-09

### Fixed

- Dependency loading for S3 (kept as a soft dependency).

## [0.17.1] - 2019-04-03

### Fixed

- S3 is a soft dependency and should not be required eagerly.

## [0.17.0] - 2019-04-03

### Added

- AWS S3 reader and writer.
- URI scheme support for paths.
- Embedded line support for line, record, and row readers.

## [0.16.2] - 2019-02-11

### Added

- Ruby 2.6 support.

## [0.16.1] - 2018-11-26

### Fixed

- Encoding cleansing could return fewer characters than requested.

## [0.16.0] - 2018-11-13

### Added

- Fixed-format support.
- Render a header directly.
- Load Symmetric Encryption if present.
- Turn xlsx files into a CSV stream.

### Changed

- Moved encoding into a separate stream.

### Removed

- Ruby 2.1 (EOL).

## [0.15.0] - 2018-10-02

### Added

- Introduced Tabular for processing streams.
- Row reader and record writer.
- Support for bzip2.
- Support for GnuPG v2.2.

### Removed

- Ability to export private keys.

## [0.12.1] - 2017-06-20

### Added

- Support for GnuPG v1.4 and v2.0.30.

## [0.12.0] - 2017-06-16

### Changed

- Refactored PGP methods to handle multiple keys and return extracted data.

## [0.11.0] - 2017-05-01

### Added

- `#encrypted?`.
- `IOStreams.copy_file`.

## [0.10.1] - 2017-03-28

### Fixed

- PGP writer error handling when the key is missing.

## [0.10.0] - 2016-09-27

### Added

- SFTP stream reader and writer.
- Read and write PGP/GPG encrypted files, with binary, compression, and compress-level options.

### Changed

- Ruby 2.1 is now the minimum, to fully support keyword arguments.
- Converted to named parameters.

## [0.9.1] - 2016-02-20

### Fixed

- Delimited reader `strip_non_printable` option.

## [0.9.0] - 2016-01-29

### Added

- Delimited and CSV readers and writers.

### Changed

- Xlsx reader now returns an Array instead of a CSV string.
- `.csv` is no longer registered by default.

## [0.8.2] - 2015-09-25

### Added

- Xlsx reader.

### Changed

- Switched the test suite to Minitest specs.

## [0.8.1] - 2015-08-27

### Fixed

- Also detect lone `\r` line terminators.

## [0.8.0] - 2015-08-25

### Added

- Delimited reader.
- Support for binary files; `encoding` can be passed as an option.

## [0.7.0] - 2015-07-13

Initial release as a standalone gem, extracted from the RocketJob streaming code.

### Added

- Stream-based readers and writers supporting daisy-chaining of multiple streams on a single source/destination.
- Streaming of zip, gzip, and encrypted files, plus user-definable formats.
- Compression and encryption for the streaming APIs.
- Copy from one stream to another, with custom options for any stream.

[2.2.1]: https://github.com/reidmorrison/iostreams/compare/v2.2.0...v2.2.1
[2.2.0]: https://github.com/reidmorrison/iostreams/compare/v2.1.0...v2.2.0
[2.1.0]: https://github.com/reidmorrison/iostreams/compare/v2.0.0...v2.1.0
[2.0.0]: https://github.com/reidmorrison/iostreams/compare/v1.11.0...v2.0.0
[1.11.0]: https://github.com/reidmorrison/iostreams/compare/v1.10.3...v1.11.0
[1.10.3]: https://github.com/reidmorrison/iostreams/compare/v1.10.2...v1.10.3
[1.10.2]: https://github.com/reidmorrison/iostreams/compare/v1.10.1...v1.10.2
[1.10.1]: https://github.com/reidmorrison/iostreams/compare/v1.10.0...v1.10.1
[1.10.0]: https://github.com/reidmorrison/iostreams/compare/v1.9.0...v1.10.0
[1.9.0]: https://github.com/reidmorrison/iostreams/compare/v1.8.0...v1.9.0
[1.8.0]: https://github.com/reidmorrison/iostreams/compare/v1.7.0...v1.8.0
[1.7.0]: https://github.com/reidmorrison/iostreams/compare/v1.6.2...v1.7.0
[1.6.2]: https://github.com/reidmorrison/iostreams/compare/v1.6.1...v1.6.2
[1.6.1]: https://github.com/reidmorrison/iostreams/compare/v1.6.0...v1.6.1
[1.6.0]: https://github.com/reidmorrison/iostreams/compare/v1.5.1...v1.6.0
[1.5.1]: https://github.com/reidmorrison/iostreams/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/reidmorrison/iostreams/compare/v1.4.0...v1.5.0
[1.4.0]: https://github.com/reidmorrison/iostreams/compare/v1.3.3...v1.4.0
[1.3.3]: https://github.com/reidmorrison/iostreams/compare/v1.3.2...v1.3.3
[1.3.2]: https://github.com/reidmorrison/iostreams/compare/v1.3.1...v1.3.2
[1.3.1]: https://github.com/reidmorrison/iostreams/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/reidmorrison/iostreams/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/reidmorrison/iostreams/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/reidmorrison/iostreams/compare/v1.1.1...v1.2.0
[1.1.1]: https://github.com/reidmorrison/iostreams/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/reidmorrison/iostreams/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/reidmorrison/iostreams/compare/v0.20.3...v1.0.0
[0.20.3]: https://github.com/reidmorrison/iostreams/compare/v0.20.2...v0.20.3
[0.20.2]: https://github.com/reidmorrison/iostreams/compare/v0.20.1...v0.20.2
[0.20.1]: https://github.com/reidmorrison/iostreams/compare/v0.20.0...v0.20.1
[0.20.0]: https://github.com/reidmorrison/iostreams/compare/v0.19.0...v0.20.0
[0.19.0]: https://github.com/reidmorrison/iostreams/compare/v0.18.0...v0.19.0
[0.18.0]: https://github.com/reidmorrison/iostreams/compare/v0.17.3...v0.18.0
[0.17.3]: https://github.com/reidmorrison/iostreams/compare/v0.17.2...v0.17.3
[0.17.2]: https://github.com/reidmorrison/iostreams/compare/v0.17.1...v0.17.2
[0.17.1]: https://github.com/reidmorrison/iostreams/compare/v0.17.0...v0.17.1
[0.17.0]: https://github.com/reidmorrison/iostreams/compare/v0.16.2...v0.17.0
[0.16.2]: https://github.com/reidmorrison/iostreams/compare/v0.16.1...v0.16.2
[0.16.1]: https://github.com/reidmorrison/iostreams/compare/v0.16.0...v0.16.1
[0.16.0]: https://github.com/reidmorrison/iostreams/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/reidmorrison/iostreams/compare/v0.12.1...v0.15.0
[0.12.1]: https://github.com/reidmorrison/iostreams/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/reidmorrison/iostreams/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/reidmorrison/iostreams/compare/v0.10.1...v0.11.0
[0.10.1]: https://github.com/reidmorrison/iostreams/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/reidmorrison/iostreams/compare/v0.9.1...v0.10.0
[0.9.1]: https://github.com/reidmorrison/iostreams/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/reidmorrison/iostreams/compare/v0.8.2...v0.9.0
[0.8.2]: https://github.com/reidmorrison/iostreams/compare/v0.8.1...v0.8.2
[0.8.1]: https://github.com/reidmorrison/iostreams/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/reidmorrison/iostreams/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/reidmorrison/iostreams/releases/tag/v0.7.0
