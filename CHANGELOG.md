## [Unreleased]

- Breaking: `Message.severity` is a `Severity` enum, `mayday` to `routine`, instead of an `int`. `Severity.digit` is the digit sent.
- `EncodeException.byteCount` and `EncodeException.bufferSize` give the UTF-8 bytes a message over the buffer size would take and the buffer size it was encoded against.
- `Message.tryParse` decodes a message with a million codes instead of throwing `StackOverflowError`.
- `Message.tryParse` takes linear time on a long run of whitespace inside a message, not quadratic.
- `Message.encode` throws for any code that isn't a capital letter and two digits, not only the first. It sent `['A00', 'B']` as `MECP/0/A00 B`, with `B` as freetext.
- `Message.truncateFreetext` cuts `freetextTail` after the last whole word that fits the buffer size, or between grapheme clusters when no whole word fits. It adds a dependency on `characters`.

## 0.1.0

- `dart run tool/fuzz.dart` fuzzes decoding and encoding. The library is unchanged.

## 0.0.1

- README: install from pub.dev, and a badge with the implemented MECP version that turns red when MECP releases a newer one.

## 0.0.0

- Initial version: MECP v1.6.1 encoder and decoder.
