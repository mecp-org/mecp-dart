/// MECP (Mesh Emergency Communication Protocol) encoder and decoder.
///
/// Follows MECP v1.6.0 §6.1. The regexes come from the upstream pack in `src/patterns.dart`.
library;

import 'dart:convert' show utf8;
import 'dart:math' show max, min;

import 'package:characters/characters.dart';

import 'src/patterns.dart' as patterns;

export 'src/patterns.dart' show mecpVersion;

const String _prefix = 'MECP/';

typedef HourMinute = ({int hour, int minute});

/// A position in decimal degrees.
///
/// A decoded position keeps the digits it was received with and encodes from
/// them: MECP v1.6.0 §6.6 rounds a coordinate as written, and a double can't
/// always carry that (48.856612499999999999 reads as the double 48.8566125).
/// Equality compares [lat] and [lon] only.
class Gps {
  final double lat;
  final double lon;
  final ({String lat, String lon})? _received;

  const Gps({required this.lat, required this.lon}) : _received = null;

  Gps._received(String lat, String lon)
      : lat = double.parse(lat),
        lon = double.parse(lon),
        _received = (lat: lat, lon: lon);

  /// The MECP v1.6.0 §6.6 canonical form; null outside ±90° latitude or ±180° longitude.
  ({String lat, String lon})? get _canonical {
    if (!(lat.abs() <= _latitudeMax && lon.abs() <= _longitudeMax)) return null;
    final decimals = _received ?? (lat: _shortestDecimal(lat), lon: _shortestDecimal(lon));
    return (lat: _canonicalCoordinate(decimals.lat), lon: _canonicalCoordinate(decimals.lon));
  }

  @override
  bool operator ==(Object other) => other is Gps && other.lat == lat && other.lon == lon;

  @override
  int get hashCode => Object.hash(lat, lon);

  /// The MECP v1.6.0 §6.6 canonical form, such as `48.652,20.1305`. Out of
  /// range, [lat] and [lon] unrounded.
  @override
  String toString() {
    final canonical = _canonical;
    return canonical == null ? '$lat,$lon' : '${canonical.lat},${canonical.lon}';
  }
}

/// Why [Message.encode] refused a message.
enum EncodeFailure {
  /// More UTF-8 bytes than the buffer size.
  tooLong,

  /// A character MECP never sends: a line break, U+FEFF or Unicode whitespace
  /// other than a space (MECP v1.6.0 §6.1 Wire, Encoders and rule 8).
  forbiddenCharacter,

  /// A value MECP can't carry: an invalid code, a field outside its
  /// encoding pattern, or one that wouldn't decode as given, such as a duration
  /// without `R03`.
  invalidField,
}

/// Thrown by [Message.encode] for a message it can't encode.
class EncodeException implements Exception {
  final EncodeFailure failure;
  final String message;

  /// For [EncodeFailure.tooLong], the UTF-8 bytes the message would take.
  final int? byteCount;

  /// For [EncodeFailure.tooLong], the buffer size the message was encoded against.
  final int? bufferSize;

  const EncodeException(this.failure, this.message, {this.byteCount, this.bufferSize});

  @override
  String toString() => 'EncodeException: $message';
}

/// The severity levels of MECP v1.6.0 §6.1.
enum Severity {
  mayday(0),
  urgent(1),
  safety(2),
  routine(3);

  const Severity(this.digit);

  /// The digit sent after `MECP/`.
  final int digit;
}

/// An MECP message: severity, codes and the freetext conventions of MECP v1.6.0 §6.1.
class Message {
  final Severity severity;
  final List<String> codes;

  final String? appDesignator;
  final Gps? gps;
  final HourMinute? timestamp;
  final String? language;
  final String? callsign;
  final String? reference;
  final int? pax;
  final Duration? duration;

  /// The freetext no convention claimed, with runs of spaces collapsed and the
  /// ends trimmed. Boundary characters next to a claimed token stay
  /// (MECP v1.6.0 §6.1 rule 7).
  final String? freetextTail;

  /// The most UTF-8 bytes a conforming message may have (MECP v1.6.0 §6.1 Wire).
  static const int maxBytes = 200;

  /// Keeps its own unmodifiable copy of [codes].
  Message({
    required this.severity,
    required List<String> codes,
    this.appDesignator,
    this.gps,
    this.timestamp,
    this.language,
    this.callsign,
    this.reference,
    this.pax,
    this.duration,
    this.freetextTail,
  }) : codes = List.unmodifiable(codes);

  /// Null when [message] isn't an MECP message.
  static Message? tryParse(String message) {
    final envelope = _envelope(_trimTrailingWhitespace(_stripLineEnding(message)));
    if (envelope == null) return null;
    final (:digit, :codes, :freetext) = envelope;
    final severity = Severity.values.firstWhere((severity) => severity.digit == digit);
    if (freetext == null) return Message(severity: severity, codes: codes);
    return _decodeFreetext(severity, codes, freetext);
  }

  /// What the upstream pack's message pattern captures, found with a loop: that
  /// pattern repeats a group for each code, and on a long enough list of codes
  /// the regex overflows the stack.
  static ({int digit, List<String> codes, String? freetext})? _envelope(String text) {
    final start = _envelopeStart.matchAsPrefix(text);
    if (start == null || _lineBreak.hasMatch(text)) return null;
    final digit = int.parse(start[1]!);
    final codes = [start[2]!];
    var position = start.end;
    while (position < text.length) {
      final whitespace = _whitespaceRun.matchAsPrefix(text, position);
      if (whitespace == null) return null;
      position = whitespace.end;
      final code = _code.matchAsPrefix(text, position);
      if (code == null ||
          (code.end < text.length && _whitespaceRun.matchAsPrefix(text, code.end) == null)) {
        return (digit: digit, codes: codes, freetext: text.substring(position));
      }
      codes.add(code[0]!);
      position = code.end;
    }
    return (digit: digit, codes: codes, freetext: null);
  }

  static Message _decodeFreetext(Severity severity, List<String> codes, String freetext) {
    // MECP v1.6.0 §6.1 rule 5: conventions decode in this order, and each claims its token
    // before the next one searches.
    final decoder = _FreetextDecoder(freetext);
    final appDesignator = codes.any(_isPrivateUse)
        ? decoder.decode(_appDesignator, null, (match) => match[1]!)
        : null;
    final gps = decoder.decode(_gps, _isGpsValid, (match) => Gps._received(match[1]!, match[2]!));
    final timestamp = decoder.decode(
        _timestamp, null, (match) => (hour: int.parse(match[1]!), minute: int.parse(match[2]!)));
    final language =
        decoder.decode(_language, null, (match) => _asciiLower(match[1]!).replaceAll('_', '-'));
    final callsign = decoder.decode(
        _callsign, (match) => match[1]!.length <= 12, (match) => _asciiUpper(match[1]!));
    final reference = decoder.decode(
        _reference,
        (match) => _referenceEncode.hasMatch('#${_normaliseReference(match[1]!)}'),
        (match) => _normaliseReference(match[1]!));
    final pax = decoder.decode(
        _pax, (match) => _isPaxValid(decoder.unclaimed, match), (match) => _clampInt(match[1]!));
    final duration = codes.contains(patterns.durationScope) ? _decodeDuration(decoder) : null;

    return Message(
      severity: severity,
      codes: codes,
      appDesignator: appDesignator,
      gps: gps,
      timestamp: timestamp,
      language: language,
      callsign: callsign,
      reference: reference,
      pax: pax,
      duration: duration,
      freetextTail: decoder.tail,
    );
  }

  bool get isDrill => codes.contains('D01') || codes.contains('D02');
  bool get isBeacon => codes.contains('B01');
  bool get isBeaconAck => codes.contains('B02');
  bool get isBeaconCancel => codes.contains('B03');

  /// The MECP v1.6.0 §6.6 canonical form of the message a receiver decodes:
  /// the codes in ascending order, the conventions in §6.1 rule 5 order with
  /// each GPS coordinate rounded to 6 fractional digits, then [freetextTail].
  /// A convention written in [freetextTail] decodes as that convention, so a
  /// tail of `bring 5pax` encodes as `5pax bring`.
  ///
  /// Throws an [EncodeException] when the message can't be encoded, or would take
  /// more than [bufferSize] UTF-8 bytes. Throws a [RangeError] unless
  /// [bufferSize] is from 1 to [maxBytes].
  String encode([int bufferSize = maxBytes]) {
    RangeError.checkValueInInterval(bufferSize, 1, maxBytes, 'bufferSize');
    final decoded = (codes.every(_codeEncode.hasMatch) ? tryParse(_assemble()) : null) ??
        (throw EncodeException(EncodeFailure.invalidField, 'codes $codes are not valid MECP'));
    final fields = <String, (Object?, Object?)>{
      'appDesignator': (appDesignator, decoded.appDesignator),
      'gps': (gps?.toString(), decoded.gps?.toString()),
      'timestamp': (timestamp, decoded.timestamp),
      'language': (language, decoded.language),
      'callsign': (callsign, decoded.callsign),
      'reference': (reference, decoded.reference),
      'pax': (pax, decoded.pax),
      'duration': (duration, decoded.duration),
    };
    for (final MapEntry(key: field, value: (given, received)) in fields.entries) {
      if (given != null && given != received) {
        throw EncodeException(
            EncodeFailure.invalidField, '$field $given would not decode as given');
      }
    }
    final message = decoded._assemble();
    final length = utf8.encode(message).length;
    if (length > bufferSize) {
      throw EncodeException(
          EncodeFailure.tooLong, '$length UTF-8 bytes, over the buffer size of $bufferSize',
          byteCount: length, bufferSize: bufferSize);
    }
    return message;
  }

  /// The fields written out in canonical order, unchecked against the decoder.
  String _assemble() {
    if (duration != null && duration!.inMicroseconds % Duration.microsecondsPerMinute != 0) {
      throw const EncodeException(
          EncodeFailure.invalidField, 'duration is not a whole number of minutes');
    }
    if (gps != null && gps!._canonical == null) {
      throw EncodeException(EncodeFailure.invalidField, 'gps $gps is out of range');
    }
    final conventions = <({String field, String token, RegExp pattern})>[
      if (appDesignator case final value?)
        (field: 'appDesignator', token: value, pattern: _appDesignatorEncode),
      if (gps case final value?) (field: 'gps', token: '$value', pattern: _gpsEncode),
      if (timestamp case final value?)
        (
          field: 'timestamp',
          token: '@${_twoDigits(value.hour)}${_twoDigits(value.minute)}',
          pattern: _timestampEncode
        ),
      if (language case final value?)
        (field: 'language', token: '@$value', pattern: _languageEncode),
      if (callsign case final value?)
        (field: 'callsign', token: '~$value', pattern: _callsignEncode),
      if (reference case final value?)
        (field: 'reference', token: '#$value', pattern: _referenceEncode),
      if (pax case final value?) (field: 'pax', token: '${value}pax', pattern: _paxEncode),
      if (duration case final value?)
        (field: 'duration', token: _durationToken(value.inMinutes), pattern: _durationEncode),
    ];
    for (final convention in conventions) {
      if (!convention.pattern.hasMatch(convention.token)) {
        throw EncodeException(EncodeFailure.invalidField,
            '${convention.field} encodes as "${convention.token}", outside its encoding pattern');
      }
    }
    final freetext = [
      for (final convention in conventions) convention.token,
      if (freetextTail case final tail?) tail,
    ].join(' ');
    final message = '$_prefix${severity.digit}/${([
      ...codes
    ]..sort()).join(' ')}${freetext.isEmpty ? '' : ' $freetext'}';
    for (final codePoint in message.runes) {
      if (_isForbidden(codePoint)) {
        throw EncodeException(EncodeFailure.forbiddenCharacter,
            'contains U+${codePoint.toRadixString(16).toUpperCase().padLeft(4, '0')}');
      }
    }
    return message;
  }

  /// [encode], but null instead of an [EncodeException].
  String? tryEncode([int bufferSize = maxBytes]) {
    try {
      return encode(bufferSize);
    } on EncodeException {
      return null;
    }
  }

  /// This message with [freetextTail] cut to fit in [bufferSize] UTF-8 bytes, the
  /// truncation MECP v1.6.0 §6.1 Encoders allows. The cut falls after the last
  /// whole word that fits, so a number isn't shortened into another value such as
  /// `12pax`, or between grapheme clusters when no whole word fits. Whitespace
  /// before the cut is dropped. The message itself when it already fits.
  ///
  /// Throws the [EncodeException] that [encode] throws for a failure other than
  /// [EncodeFailure.tooLong], or for the message without [freetextTail] when even
  /// that is too long. Throws a [RangeError] unless [bufferSize] is from 1 to
  /// [maxBytes].
  Message truncateFreetext([int bufferSize = maxBytes]) {
    try {
      encode(bufferSize);
      return this;
    } on EncodeException catch (exception) {
      if (exception.failure != EncodeFailure.tooLong || freetextTail == null) rethrow;
    }
    final clusters = freetextTail!.characters;
    Message withClusters(int count) => _withFreetextTail(clusters.take(count).string);
    withClusters(0).encode(bufferSize);
    var fits = 0;
    var tooLong = clusters.length;
    while (tooLong - fits > 1) {
      final middle = (fits + tooLong) ~/ 2;
      if (withClusters(middle).tryEncode(bufferSize) == null) {
        tooLong = middle;
      } else {
        fits = middle;
      }
    }
    bool isWhitespace(String cluster) => _whitespace.hasMatch(cluster);
    final kept = clusters.take(fits).toList();
    if (!isWhitespace(clusters.elementAt(fits))) {
      final wordStart = kept.lastIndexWhere(isWhitespace) + 1;
      if (wordStart > 0) kept.removeRange(wordStart, kept.length);
    }
    while (kept.isNotEmpty && isWhitespace(kept.last)) {
      kept.removeLast();
    }
    return _withFreetextTail(kept.join());
  }

  Message _withFreetextTail(String tail) => Message(
        severity: severity,
        codes: codes,
        appDesignator: appDesignator,
        gps: gps,
        timestamp: timestamp,
        language: language,
        callsign: callsign,
        reference: reference,
        pax: pax,
        duration: duration,
        freetextTail: tail.isEmpty ? null : tail,
      );

  /// Every field but [codes]: records compare and hash structurally, lists don't.
  Object get _fields => (
        severity,
        appDesignator,
        gps,
        timestamp,
        language,
        callsign,
        reference,
        pax,
        duration,
        freetextTail
      );

  @override
  bool operator ==(Object other) =>
      other is Message &&
      other._fields == _fields &&
      other.codes.length == codes.length &&
      Iterable.generate(codes.length).every((index) => other.codes[index] == codes[index]);

  @override
  int get hashCode => Object.hash(_fields, Object.hashAll(codes));
}

const int _intMax = 2147483647;
const int _minutesPerDay = 1440;

/// Never on the wire: line breaks (MECP v1.6.0 §6.1 Wire), BOM and Unicode whitespace
/// (MECP v1.6.0 §6.1 rule 8).
bool _isForbidden(int codePoint) =>
    codePoint == 0x0A ||
    codePoint == 0x0C ||
    codePoint == 0x0D ||
    codePoint == 0x85 ||
    codePoint == 0x2028 ||
    codePoint == 0x2029 ||
    codePoint == 0xFEFF ||
    codePoint == 0xA0 ||
    codePoint == 0x1680 ||
    (codePoint >= 0x2000 && codePoint <= 0x200A) ||
    codePoint == 0x202F ||
    codePoint == 0x205F ||
    codePoint == 0x3000;

/// MECP v1.6.0 §6.1 rule 4: `(?:^|B)(?:pattern)(B|$)`. The right boundary is the last
/// group so the token's end is known (MECP v1.6.0 §6.1 rules 6 and 7).
RegExp _wrap(String pattern) =>
    RegExp('(?:^|${patterns.boundaryPattern})(?:$pattern)(${patterns.boundaryPattern}|\$)');

RegExp _anchor(String pattern) => RegExp('^(?:$pattern)\$');

final _envelopeStart = RegExp('MECP/([0-3])/([A-Z][0-9]{2})');
final _code = RegExp('[A-Z][0-9]{2}');
final _codeEncode = _anchor(_code.pattern);
final _lineBreak = RegExp('[\\n\\f\\r\\u0085\\u2028\\u2029]');
final _whitespaceRun = RegExp('${patterns.whitespacePattern}+');
final _whitespace = _anchor(patterns.whitespacePattern);
final _boundary = _anchor(patterns.boundaryPattern);
final _appDesignator = _wrap(patterns.appDesignatorDecodePattern);
final _gps = _wrap(patterns.gpsDecodePattern);
final _timestamp = _wrap(patterns.timestampDecodePattern);
final _language = _wrap(patterns.languageDecodePattern);
final _callsign = _wrap(patterns.callsignDecodePattern);
final _reference = _wrap(patterns.referenceDecodePattern);
final _pax = _wrap(patterns.paxDecodePattern);
final _durations = {
  for (final kind in _DurationKind.values) kind: _wrap(patterns.durationDecodePatterns[kind.index]),
};

final _appDesignatorEncode = _anchor(patterns.appDesignatorEncodePattern);
final _gpsEncode = _anchor(patterns.gpsEncodePattern);
final _timestampEncode = _anchor(patterns.timestampEncodePattern);
final _languageEncode = _anchor(patterns.languageEncodePattern);
final _callsignEncode = _anchor(patterns.callsignEncodePattern);
final _referenceEncode = _anchor(patterns.referenceEncodePattern);
final _paxEncode = _anchor(patterns.paxEncodePattern);
final _durationEncode = _anchor(patterns.durationEncodePatterns.join('|'));

/// The match minus the one-code-point boundary on each side (MECP v1.6.0 §6.1 rule 7).
int _tokenStart(RegExpMatch match) =>
    match[0]!.isNotEmpty && _boundary.hasMatch(match[0]![0]) ? match.start + 1 : match.start;
int _tokenEnd(RegExpMatch match) => match.end - match[match.groupCount]!.length;

// Dart has no capture-group offsets. In the pax and duration patterns only
// letters (ETA) or zeros come before group 1, and group 1 can't start with a
// zero where zeros come before it, so its first occurrence in the token is it.
int _group1Start(String text, RegExpMatch match) => text.indexOf(match[1]!, _tokenStart(match));

/// The freetext and the characters claimed so far (MECP v1.6.0 §6.1 rule 5).
class _FreetextDecoder {
  final String text;
  final List<bool> _claimed;

  _FreetextDecoder(this.text) : _claimed = List.filled(text.length, false);

  T? decode<T>(RegExp pattern, bool Function(RegExpMatch)? isValid, T Function(RegExpMatch) value) {
    final match = firstValid(pattern, isValid);
    if (match == null) return null;
    claim(match);
    return value(match);
  }

  /// MECP v1.6.0 §6.1 rules 5 and 6: the first match by position whose token is unclaimed and
  /// passes [isValid]. A failed match resumes the search at its token's end.
  RegExpMatch? firstValid(RegExp pattern, bool Function(RegExpMatch)? isValid) {
    var position = 0;
    while (position <= text.length) {
      // Searching from position keeps ^ anchored at the start of the freetext.
      final match = pattern.allMatches(text, position).firstOrNull;
      if (match == null) return null;
      if (!_overlapsClaim(match) && (isValid == null || isValid(match))) return match;
      position = max(_tokenEnd(match), match.start + 1);
    }
    return null;
  }

  void claim(RegExpMatch match) {
    _claimed.fillRange(_tokenStart(match), _tokenEnd(match), true);
    _unclaimed = null;
  }

  bool _overlapsClaim(RegExpMatch match) =>
      _claimed.getRange(_tokenStart(match), _tokenEnd(match)).contains(true);

  String? _unclaimed;

  /// [text] with each claimed character read as a space, for the checks that look
  /// around a match (MECP v1.6.0 §6.1 rule 6).
  String get unclaimed => _unclaimed ??= String.fromCharCodes([
        for (var index = 0; index < text.length; index++)
          _claimed[index] ? 0x20 : text.codeUnitAt(index),
      ]);

  /// MECP v1.6.0 §6.6 rule 3.
  String? get tail {
    final remaining = String.fromCharCodes([
      for (var index = 0; index < text.length; index++)
        if (!_claimed[index]) text.codeUnitAt(index),
    ]);
    final collapsed = remaining.split(_whitespaceRun).where((word) => word.isNotEmpty).join(' ');
    return collapsed.isEmpty ? null : collapsed;
  }
}

bool _isPrivateUse(String code) => code.startsWith(patterns.appDesignatorScopeCategory);

/// Parse an ASCII digit run, clamping huge values to the int32 maximum. MECP sets
/// no upper bound; this package clamps so a huge count neither fails to parse nor
/// overflows [Duration], and stays exact when compiled to JavaScript.
/// [int.tryParse] is null past 64 bits on the VM and inexact past 2^53 on the web.
int _clampInt(String digits) => min(int.tryParse(digits) ?? _intMax, _intMax);

int _clamp(int value) => value > _intMax ? _intMax : value;

String _twoDigits(int value) => value.toString().padLeft(2, '0');

/// In the order of patterns.durationDecodePatterns.
enum _DurationKind { hoursMinutes, hours, minutes, days, bareNumber }

int _minutes(_DurationKind kind, RegExpMatch match) {
  final leading = _clampInt(match[1]!);
  return switch (kind) {
    _DurationKind.hoursMinutes => _clamp(leading * 60 + _clampInt(match[2]!)),
    _DurationKind.hours => _clamp(leading * 60),
    _DurationKind.days => _clamp(leading * _minutesPerDay),
    _DurationKind.minutes || _DurationKind.bareNumber => leading,
  };
}

String _durationToken(int minutes) {
  if (minutes > 0 && minutes % _minutesPerDay == 0) return '${minutes ~/ _minutesPerDay}d';
  if (minutes < 60) return '${minutes}min';
  final remainder = minutes % 60;
  return remainder == 0 ? '${minutes ~/ 60}h' : '${minutes ~/ 60}h${remainder}min';
}

const int _gpsFractionDigits = 6;
const double _latitudeMax = 90, _longitudeMax = 180;
final _sign = RegExp('^[+-]');
final _trailingZeros = RegExp(r'0+$');

/// The shortest decimal that reads back as [value], as a decoder would have received it.
String _shortestDecimal(double value) {
  final magnitude = value.abs();
  // Dart writes values below 1e-6 with an exponent. Only their first 7
  // fractional digits matter to [_canonicalCoordinate], and those are
  // 0.0000005 or 0.0000000.
  if (magnitude > 0 && magnitude < 1e-6) {
    if (magnitude < 5e-7) return '0.0';
    return value.isNegative ? '-0.0000005' : '0.0000005';
  }
  return value.toString();
}

/// MECP v1.6.0 §6.6: [decimal] rounded half away from zero to 6 fractional
/// digits, without `+`, leading zeros, trailing fractional zeros (one kept) or
/// `-` on zero.
String _canonicalCoordinate(String decimal) {
  final [whole, fraction] = decimal.replaceFirst(_sign, '').split('.');
  final fractionDigits = fraction.padRight(_gpsFractionDigits + 1, '0');
  var scaled = int.parse(whole + fractionDigits.substring(0, _gpsFractionDigits));
  if (fractionDigits.codeUnitAt(_gpsFractionDigits) >= 0x35) scaled++;
  final digits = scaled.toString().padLeft(_gpsFractionDigits + 1, '0');
  final split = digits.length - _gpsFractionDigits;
  final kept = digits.substring(split).replaceFirst(_trailingZeros, '');
  final canonical = '${digits.substring(0, split)}.${kept.isEmpty ? '0' : kept}';
  return decimal.startsWith('-') && scaled != 0 ? '-$canonical' : canonical;
}

bool _isDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;

/// Whether group 1 is the fractional part of a decimal: `1.5`, `2,5`.
bool _isDecimalFraction(String text, int group1Start) =>
    group1Start >= 2 &&
    (text[group1Start - 1] == '.' || text[group1Start - 1] == ',') &&
    _isDigit(text.codeUnitAt(group1Start - 2));

final _minuteDigits = RegExp(r'^[0-5][0-9]$');
final _hourBeforeColon = RegExp(r'(?:^|[^0-9])(?:[01]?[0-9]|2[0-3])$');

/// A one- or two-digit hour and the non-digit before it: all [_hourBeforeColon] reads.
const int _hourBeforeColonLength = 3;

/// Whether group 1 is the minute field of an `H:MM` clock, with or without `@`.
bool _isColonClockMinutes(String text, int group1Start, String digits) =>
    group1Start >= 1 &&
    text[group1Start - 1] == ':' &&
    _minuteDigits.hasMatch(digits) &&
    _hourBeforeColon.hasMatch(
        text.substring(max(0, group1Start - 1 - _hourBeforeColonLength), group1Start - 1));

/// The guards read the number with its leading zeros, which start the pax token.
bool _isPaxValid(String text, RegExpMatch match) {
  final numberStart = _tokenStart(match);
  final number = text.substring(numberStart, _group1Start(text, match) + match[1]!.length);
  return !_isDecimalFraction(text, numberStart) && !_isColonClockMinutes(text, numberStart, number);
}

bool _isGpsValid(RegExpMatch match) {
  final lat = double.parse(match[1]!), lon = double.parse(match[2]!);
  return lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180;
}

final _decimalMarkThenDigit = RegExp('[.,][0-9]');
final _colonThenMinutes = RegExp(':[0-5][0-9]');

bool _isDurationValid(String text, _DurationKind kind, RegExpMatch match) {
  if (_minutes(kind, match) <= 0) return false;
  final group1Start = _group1Start(text, match);
  if (_isColonClockMinutes(text, group1Start, match[1]!)) return false;
  if (kind != _DurationKind.bareNumber) return !_isDecimalFraction(text, group1Start);
  if (match[2] != null) return false;
  // `1.5h` is not 1 minute, and `14:30` is a clock, not an ETA.
  final group1End = group1Start + match[1]!.length;
  return !text.startsWith(_decimalMarkThenDigit, group1End) &&
      !text.startsWith(_colonThenMinutes, group1End);
}

Duration? _decodeDuration(_FreetextDecoder decoder) {
  RegExpMatch? best;
  var bestKind = _DurationKind.hoursMinutes;
  for (final MapEntry(key: kind, value: pattern) in _durations.entries) {
    // The bare number is only a fallback.
    if (kind == _DurationKind.bareNumber && best != null) break;
    final match =
        decoder.firstValid(pattern, (match) => _isDurationValid(decoder.unclaimed, kind, match));
    // First by position; on a tie the earlier pattern (already in best) wins.
    if (match != null && (best == null || match.start < best.start)) {
      best = match;
      bestKind = kind;
    }
  }
  if (best == null) return null;
  decoder.claim(best);
  return Duration(minutes: _minutes(bestKind, best));
}

final _separatorRun = RegExp('[_-]+');

String _normaliseReference(String tag) => _asciiLower(tag).replaceAll(_separatorRun, '-');

// ASCII-only case folding (MECP v1.6.0 §6.1 rule 5): never locale-sensitive.
String _asciiLower(String text) => String.fromCharCodes(text.codeUnits
    .map((codeUnit) => codeUnit >= 0x41 && codeUnit <= 0x5A ? codeUnit + 32 : codeUnit));
String _asciiUpper(String text) => String.fromCharCodes(text.codeUnits
    .map((codeUnit) => codeUnit >= 0x61 && codeUnit <= 0x7A ? codeUnit - 32 : codeUnit));

/// A loop, because a `whitespace+$` regex retries from each whitespace character of
/// a run that doesn't end the text, which takes time quadratic in the run's length.
String _trimTrailingWhitespace(String text) {
  var end = text.length;
  while (end > 0 && _whitespace.hasMatch(text[end - 1])) {
    end--;
  }
  return text.substring(0, end);
}

String _stripLineEnding(String message) {
  if (message.endsWith('\r\n')) return message.substring(0, message.length - 2);
  if (message.endsWith('\n') || message.endsWith('\r')) {
    return message.substring(0, message.length - 1);
  }
  return message;
}
