import 'dart:convert';
import 'dart:io';

import 'package:mecp/mecp.dart' as mecp;
import 'package:test/test.dart';

dynamic readJson(String path) => jsonDecode(File('test/data/$path').readAsStringSync());

const fields = [
  'appDesignator',
  'pax',
  'gps',
  'timestamp',
  'language',
  'callsign',
  'reference',
  'duration',
];

String twoDigits(int value) => value.toString().padLeft(2, '0');
String hourMinute(mecp.HourMinute time) => '${twoDigits(time.hour)}:${twoDigits(time.minute)}';

Map<String, Object?> conventionsJson(mecp.Message message) => {
      'appDesignator': message.appDesignator,
      'pax': message.pax,
      'gps': message.gps == null ? null : {'lat': message.gps!.lat, 'lon': message.gps!.lon},
      'timestamp': message.timestamp == null ? null : hourMinute(message.timestamp!),
      'language': message.language,
      'callsign': message.callsign,
      'reference': message.reference,
      'duration': message.duration?.inMinutes,
    };

/// The message an encoder is given for a case: its `message` and `expect`.
mecp.Message encoderInput(Map<String, dynamic> rest, Map<String, dynamic> expected) {
  final gps = expected['gps'] as Map<String, dynamic>?;
  final timestamp = (expected['timestamp'] as String?)?.split(':').map(int.parse).toList();
  final freetext = rest['freetext'] as String;
  return mecp.Message(
    severity: mecp.Severity.values.firstWhere((severity) => severity.digit == rest['severity']),
    codes: (rest['codes'] as List).cast<String>(),
    appDesignator: expected['appDesignator'] as String?,
    gps: gps == null
        ? null
        : mecp.Gps(lat: (gps['lat'] as num).toDouble(), lon: (gps['lon'] as num).toDouble()),
    timestamp: timestamp == null ? null : (hour: timestamp[0], minute: timestamp[1]),
    language: expected['language'] as String?,
    callsign: expected['callsign'] as String?,
    reference: expected['reference'] as String?,
    pax: expected['pax'] as int?,
    duration: expected['duration'] == null ? null : Duration(minutes: expected['duration'] as int),
    freetextTail: freetext.isEmpty ? null : freetext,
  );
}

/// §6.1 Encoders: an encoder refuses more than 200 bytes or a byte-order mark.
bool isTransmittable(String message) =>
    utf8.encode(message).length <= 200 && !message.contains('\uFEFF');

// The JSON number 48.856612499999999999 and 48.8566125 are the same double, but
// §6.6 rounds coordinates as written, so a double can't carry this case's input.
const coordinateBeyondDoublePrecision =
    'GPS: round from the capture digit string, not the IEEE double';

void main() {
  group('upstream freetext', () {
    test('schemaVersion', () {
      expect(readJson('upstream/freetext/manifest.json')['schemaVersion'], 3);
    });
    for (final upstreamTest in readJson('upstream/freetext/tests.json') as List) {
      test(upstreamTest['title'], () {
        final message = mecp.Message.tryParse(upstreamTest['input'] as String);
        final expected = upstreamTest['expect'] as Map<String, dynamic>?;
        if (expected == null) return expect(message, isNull);
        expect(message, isNotNull);
        expect(conventionsJson(message!), {for (final field in fields) field: expected[field]});
        final rest = upstreamTest['message'] as Map<String, dynamic>;
        final freetext = rest['freetext'] as String;
        expect([message.severity.digit, message.codes, message.freetextTail],
            [rest['severity'], rest['codes'], freetext.isEmpty ? null : freetext]);
      });
      if (upstreamTest['canonical'] case final String canonical) {
        test('encode: ${upstreamTest['title']}',
            skip: upstreamTest['title'] == coordinateBeyondDoublePrecision, () {
          final encoded = encoderInput(upstreamTest['message'], upstreamTest['expect']).tryEncode();
          expect(encoded, isTransmittable(canonical) ? canonical : isNull);
        });
        test('re-encode: ${upstreamTest['title']}', () {
          final decoded = mecp.Message.tryParse(upstreamTest['input'] as String)!;
          expect(decoded.tryEncode(), isTransmittable(canonical) ? canonical : isNull);
        });
      }
    }
  });

  group('clamps a number too large for 32 bits', () {
    const int32Max = 2147483647;
    test('in a person count', () {
      expect(mecp.Message.tryParse('MECP/1/S01 99999999999999999999pax')!.pax, int32Max);
    });
    test('in a duration', () {
      expect(mecp.Message.tryParse('MECP/2/R03 99999999999999999999min')!.duration!.inMinutes,
          int32Max);
      expect(mecp.Message.tryParse('MECP/2/R03 2147483647h')!.duration!.inMinutes, int32Max);
    });
  });

  // Each input took about 20 seconds when every rejected match rescanned the freetext.
  // A test timeout can't interrupt a synchronous parse, so the parse is timed.
  group('decodes in linear time', () {
    mecp.Message parseQuickly(String codes, String token) {
      final stopwatch = Stopwatch()..start();
      final message = mecp.Message.tryParse('$codes ${List.filled(16000, token).join(' ')}')!;
      expect(stopwatch.elapsed, lessThan(Duration(seconds: 2)));
      return message;
    }

    test('past decimal fractions before pax', () {
      expect(parseQuickly('MECP/1/S01', '1.5pax').pax, isNull);
    });
    test('past clock minutes before pax', () {
      expect(parseQuickly('MECP/1/S01', '1:30pax').pax, isNull);
    });
    test('past decimal fractions before a duration', () {
      expect(parseQuickly('MECP/2/R03', '1.5h').duration, isNull);
    });
    test('past clock minutes before a duration', () {
      expect(parseQuickly('MECP/2/R03', '1:30h').duration, isNull);
    });
    test('past a long run of spaces', () {
      final stopwatch = Stopwatch()..start();
      final message = mecp.Message.tryParse('MECP/1/S01 a${' ' * 50000}b')!;
      expect(stopwatch.elapsed, lessThan(Duration(seconds: 2)));
      expect(message.freetextTail, 'a b');
    });
  });

  test('decodes a million codes', () {
    final message = mecp.Message.tryParse('MECP/1/S01${' M01' * 1000000} help')!;
    expect(message.codes.length, 1000001);
    expect(message.freetextTail, 'help');
  });

  Matcher throwsEncodeFailure(mecp.EncodeFailure failure) => throwsA(
      isA<mecp.EncodeException>().having((exception) => exception.failure, 'failure', failure));

  group('encode', () {
    test('writes a position in canonical form', () {
      expect('${mecp.Gps(lat: 48.6520, lon: -20.13050049)}', '48.652,-20.1305');
    });
    test('writes an out-of-range position unrounded', () {
      expect('${mecp.Gps(lat: 95.1234567, lon: 0)}', '95.1234567,0.0');
    });
    test('throws over the buffer size', () {
      final message = mecp.Message(severity: mecp.Severity.routine, codes: ['T05']);
      expect(message.encode(10), 'MECP/3/T05');
      expect(() => message.encode(9), throwsEncodeFailure(mecp.EncodeFailure.tooLong));
    });
    test('gives the byte count and buffer size of a message over the buffer size', () {
      final message = mecp.Message(
          severity: mecp.Severity.routine, codes: const ['T05'], freetextTail: 'caf\u00e9' * 50);
      expect(
          () => message.encode(180),
          throwsA(isA<mecp.EncodeException>()
              .having((exception) => exception.byteCount, 'byteCount', 261)
              .having((exception) => exception.bufferSize, 'bufferSize', 180)));
    });
    test('gives no byte count or buffer size for other failures', () {
      final withoutSizes = throwsA(isA<mecp.EncodeException>()
          .having((exception) => exception.byteCount, 'byteCount', isNull)
          .having((exception) => exception.bufferSize, 'bufferSize', isNull));
      expect(() => mecp.Message(severity: mecp.Severity.routine, codes: ['t05']).encode(),
          withoutSizes);
      expect(
          () => mecp.Message(severity: mecp.Severity.routine, codes: ['T05'], freetextTail: 'a\nb')
              .encode(),
          withoutSizes);
    });
    test('defaults the buffer size to 200 bytes', () {
      mecp.Message withTail(int length) => mecp.Message(
          severity: mecp.Severity.routine, codes: const ['T05'], freetextTail: 'x' * length);
      expect(withTail(189).encode(), hasLength(200));
      expect(() => withTail(190).encode(), throwsEncodeFailure(mecp.EncodeFailure.tooLong));
    });
    test('rejects a buffer size outside 1 to 200 bytes', () {
      final message = mecp.Message(severity: mecp.Severity.routine, codes: const ['T05']);
      expect(() => message.encode(201), throwsRangeError);
      expect(() => message.encode(0), throwsRangeError);
    });
    test('encodes a convention in the tail as that convention', () {
      final message =
          mecp.Message(severity: mecp.Severity.urgent, codes: ['S01'], freetextTail: 'bring  5pax');
      expect(message.encode(), 'MECP/1/S01 5pax bring');
    });
    test('throws for a field that would not decode as given', () {
      expect(
          () => mecp.Message(
                  severity: mecp.Severity.routine, codes: ['T05'], callsign: 'ABCDEFGHIJKLM')
              .encode(),
          throwsEncodeFailure(mecp.EncodeFailure.invalidField));
      expect(
          () => mecp.Message(severity: mecp.Severity.routine, codes: ['T05'], appDesignator: 'rem')
              .encode(),
          throwsEncodeFailure(mecp.EncodeFailure.invalidField));
    });
    test('throws for a value outside its encoding pattern', () {
      expect(
          () => mecp.Message(severity: mecp.Severity.routine, codes: ['T05'], language: 'EN')
              .encode(),
          throwsEncodeFailure(mecp.EncodeFailure.invalidField));
      expect(
          () => mecp.Message(
                  severity: mecp.Severity.routine,
                  codes: ['T05'],
                  gps: mecp.Gps(lat: 95.0, lon: 0.0))
              .encode(),
          throwsEncodeFailure(mecp.EncodeFailure.invalidField));
    });
    test('throws for an invalid code', () {
      expect(() => mecp.Message(severity: mecp.Severity.routine, codes: ['t05']).encode(),
          throwsEncodeFailure(mecp.EncodeFailure.invalidField));
    });
    test('throws for an invalid code that would still decode', () {
      for (final codes in [
        ['A00', 'B'],
        ['A00', 't05'],
        ['T05 T05'],
      ]) {
        expect(() => mecp.Message(severity: mecp.Severity.routine, codes: codes).encode(),
            throwsEncodeFailure(mecp.EncodeFailure.invalidField),
            reason: '$codes');
      }
    });
    test('throws for a forbidden character', () {
      final message =
          mecp.Message(severity: mecp.Severity.routine, codes: ['T05'], freetextTail: 'a\nb');
      expect(() => message.encode(), throwsEncodeFailure(mecp.EncodeFailure.forbiddenCharacter));
    });
  });

  group('truncateFreetext', () {
    mecp.Message withTail(String tail) =>
        mecp.Message(severity: mecp.Severity.routine, codes: const ['T05'], freetextTail: tail);
    test('keeps a message that fits', () {
      final message = withTail('ab');
      expect(message.truncateFreetext(), same(message));
    });
    test('keeps the most of the tail that fits', () {
      final truncated = withTail('x' * 300).truncateFreetext();
      expect(truncated.freetextTail, 'x' * 189);
      expect(truncated.encode(), hasLength(200));
    });
    test('cuts the tail between grapheme clusters', () {
      expect(withTail('ab\u{1F1E8}\u{1F1E6}').truncateFreetext(17).freetextTail, 'ab');
      expect(withTail('ab\u{1F469}\u200D\u{1F467}').truncateFreetext(20).freetextTail, 'ab');
    });
    test('cuts back to the last whitespace', () {
      expect(withTail('bring 12paxton').truncateFreetext(22).freetextTail, 'bring');
    });
    test('drops whitespace before the cut', () {
      expect(withTail('ab cd').truncateFreetext(14).freetextTail, 'ab');
    });
    test('throws when the message is too long without its tail', () {
      expect(() => withTail('ab').truncateFreetext(9),
          throwsEncodeFailure(mecp.EncodeFailure.tooLong));
    });
    test('throws for a failure other than the length', () {
      expect(() => withTail('a\nb${'x' * 300}').truncateFreetext(),
          throwsEncodeFailure(mecp.EncodeFailure.forbiddenCharacter));
    });
  });

  test('decodes severity digits 0 to 3 as MAYDAY to ROUTINE', () {
    expect(
        [for (final digit in '0123'.split('')) mecp.Message.tryParse('MECP/$digit/T05')!.severity],
        [mecp.Severity.mayday, mecp.Severity.urgent, mecp.Severity.safety, mecp.Severity.routine]);
  });

  test('keeps its codes when the given list changes', () {
    final codes = ['M01'];
    final message = mecp.Message(severity: mecp.Severity.mayday, codes: codes);
    final hashCode = message.hashCode;
    codes.add('M02');
    expect(message.codes, ['M01']);
    expect(message.hashCode, hashCode);
  });

  test('beacon helpers', () {
    final message = mecp.Message.tryParse('MECP/0/B01 B02 B03')!;
    expect(message.isBeacon, isTrue);
    expect(message.isBeaconAck, isTrue);
    expect(message.isBeaconCancel, isTrue);
    expect(mecp.Message.tryParse('MECP/0/M01')!.isBeacon, isFalse);
    expect(mecp.mecpVersion, '1.6.1');
  });
}
