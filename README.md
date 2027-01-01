# mecp

[![pub](https://img.shields.io/pub/v/mecp)](https://pub.dev/packages/mecp)
[![Implements MECP](https://img.shields.io/endpoint?url=https%3A%2F%2Fmecp-org.github.io%2Fmecp-dart%2Fmecp.json)](https://github.com/mecp-org/MECP/releases)

Encoder and decoder for [MECP](https://github.com/mecp-org/MECP) (Mesh Emergency Communication Protocol) v1.6.1 in pure Dart.

An MECP message is one line of at most 200 UTF-8 bytes: a severity, one or more codes, and optional freetext.

```text
MECP/0/M01 M06 need help 2pax 48.6520,20.1305
```

The decoder reads the §6.1 freetext conventions: app designator, GPS position, timestamp, language, callsign, reference, person count and duration (with `R03`).

## Install

```sh
dart pub add mecp
```

## Use

```dart
import 'package:mecp/mecp.dart';

final message = Message.tryParse('MECP/0/M01 M06 need help 2pax 48.6520,20.1305');
message?.pax; // 2
message?.gps; // 48.652,20.1305
message?.freetextTail; // need help

final reply = Message(severity: Severity.routine, codes: ['R03'], duration: Duration(minutes: 45));
reply.encode(); // MECP/3/R03 45min
```

`tryParse` returns null for text that is not an MECP message. `encode` writes the §6.6 canonical form: codes in ascending order, then the conventions, with GPS rounded to 6 fractional digits. A decoded position re-encodes from the digits it was received with. `encode` throws an `EncodeException`, whose `failure` says why, when the message can't be encoded or would exceed the buffer size (`Message.maxBytes`, 200, by default). `tryEncode` returns null instead. A buffer size over 200 throws a `RangeError`. `truncateFreetext` returns the message with `freetextTail` cut after the last whole word that fits the buffer size, or between grapheme clusters when no whole word fits, the truncation §6.1 allows. See [example/mecp_example.dart](example/mecp_example.dart).

## Conformance

`dart test` runs the MECP v1.6.0 freetext conformance suite, vendored in `test/data/upstream/freetext/`: decoding, and encoding to each case's canonical form.

`dart run tool/fuzz.dart` fuzzes for 60 seconds (or the number of seconds given) with random mutations of the suite's inputs: any string through `Message.tryParse` and `encode`, and each canonical form must encode to itself. It prints the first failing input.

## License

MIT. The vendored conformance files are from [mecp-org/MECP](https://github.com/mecp-org/MECP), under CC0 1.0.
