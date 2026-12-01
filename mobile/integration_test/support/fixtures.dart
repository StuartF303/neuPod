// SPDX-License-Identifier: MPL-2.0

// The format and gapless fixtures (integration_test/assets/audio, with its
// manifest.json and README.md) as files the engines can open, and the tiny
// generated files the playback rules need (a long tone, a damaged file).

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';

const _assetFolder = 'integration_test/assets/audio';

/// The fixture manifest (`manifest.json`) and the fixture files copied out of
/// the asset bundle into the temporary folder (the engine plays file URIs).
class AudioFixtures {
  AudioFixtures._(this.manifest);

  /// The decoded `manifest.json`.
  final Map<String, dynamic> manifest;

  static Future<AudioFixtures> load() async {
    final text = await rootBundle.loadString('$_assetFolder/manifest.json');
    return AudioFixtures._(jsonDecode(text) as Map<String, dynamic>);
  }

  List<Map<String, dynamic>> get files =>
      (manifest['files'] as List).cast<Map<String, dynamic>>();

  Map<String, dynamic> file(String path) =>
      files.firstWhere((f) => f['path'] == path);

  List<Map<String, dynamic>> get pairs =>
      (manifest['gapless_pairs'] as List).cast<Map<String, dynamic>>();

  /// The fixture [name] as a file in the temporary folder.
  Future<File> copy(String name) async {
    final file = File('${Directory.systemTemp.path}/neupod_fixtures/$name');
    if (file.existsSync()) return file;
    final data = await rootBundle.load('$_assetFolder/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file;
  }

  Future<String> uri(String name) async => (await copy(name)).uri.toString();
}

/// A mono 16-bit 44.1 kHz WAV of a quiet 440 Hz tone, [length] long, in the
/// temporary folder; its file URI. For the rules that need a track longer
/// than the 4 s skip-back boundary (the bundled fixtures are 1 to 2 s).
Future<String> toneWavUri(String name, Duration length) async {
  const rate = 44100;
  final frames = rate * length.inMilliseconds ~/ 1000;
  final bytes = ByteData(44 + frames * 2);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      bytes.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  bytes.setUint32(4, 36 + frames * 2, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bytes
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bytes.setUint32(40, frames * 2, Endian.little);
  for (var i = 0; i < frames; i++) {
    bytes.setInt16(
      44 + i * 2,
      (sin(2 * pi * 440 * i / rate) * 1000).round(),
      Endian.little,
    );
  }
  final file = File('${Directory.systemTemp.path}/neupod_rules/$name.wav');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
  return file.uri.toString();
}

/// A damaged file: the start of a FLAC header (so it looks like one) and then
/// noise, with the extension [ext]. Every engine must fail to open or decode
/// it. Its file URI.
Future<String> damagedUri(String name, {String ext = 'flac'}) async {
  final random = Random(7);
  final body = Uint8List.fromList([
    ...'fLaC'.codeUnits,
    for (var i = 0; i < 4096; i++) random.nextInt(256),
  ]);
  final file = File('${Directory.systemTemp.path}/neupod_rules/$name.$ext');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(body, flush: true);
  return file.uri.toString();
}
