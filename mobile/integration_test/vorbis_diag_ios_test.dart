// SPDX-License-Identifier: MPL-2.0

// TEMPORARY DIAGNOSTIC (to be removed before review): why iOS CI's
// audio_decode_test saw vorbis_44k_st.ogg correlate 0.696 at lag 0 in its
// alignment window (frame 32947) when a local simulator gives 0.9999. Plays
// the fixture twice in a row with the PCM capture on, as that test does,
// and prints, per 1024-frame block of the first copy, the correlation with
// the ideal source sweep (manifest "signal": sin, linear 300 to 3000 Hz over
// the file) at lag 0 and the best lag within 64 frames, and the level ratio.
// Only blocks under 0.99 are printed, then a summary.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:neupod_audio/neupod_audio.dart';

const _fixtures = 'integration_test/assets/audio';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final audio = NeupodAudio();
  late Map<String, Map<String, dynamic>> manifest;

  setUpAll(() async {
    final json = jsonDecode(
      await rootBundle.loadString('$_fixtures/manifest.json'),
    ) as Map<String, dynamic>;
    manifest = {
      for (final f in (json['files'] as List).cast<Map<String, dynamic>>())
        f['path'] as String: f,
    };
  });

  Future<String> fixture(String name, String as) async {
    final file = File('${Directory.systemTemp.path}/neupod_diag/$as');
    final data = await rootBundle.load('$_fixtures/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file.uri.toString();
  }

  Future<void> ended(String q) async {
    final done = Completer<void>();
    final sub = audio.events.listen((e) {
      if (e.queueId == q &&
          e.status == EngineStatus.ended &&
          !done.isCompleted) {
        done.complete();
      }
    });
    try {
      await done.future.timeout(const Duration(seconds: 30));
    } finally {
      await sub.cancel();
    }
  }

  double corr(List<double> x, List<double> y) {
    final n = x.length;
    final mx = x.reduce((a, b) => a + b) / n;
    final my = y.reduce((a, b) => a + b) / n;
    var sxy = 0.0, sxx = 0.0, syy = 0.0;
    for (var i = 0; i < n; i++) {
      sxy += (x[i] - mx) * (y[i] - my);
      sxx += (x[i] - mx) * (x[i] - mx);
      syy += (y[i] - my) * (y[i] - my);
    }
    return sxx > 0 && syy > 0 ? sxy / sqrt(sxx * syy) : double.nan;
  }

  Future<void> diagnose(String name, int run) async {
    final spec = manifest[name]!;
    final rate = spec['rate'] as int;
    final total = spec['frames'] as int;
    final sweep = spec['sweep'] as Map<String, dynamic>;
    final f0 = (sweep['f0'] as num).toDouble();
    final f1 = (sweep['f1'] as num).toDouble();
    final span = (sweep['total'] as int) / rate;
    double ideal(int i) {
      final t = i / rate;
      return 0.5 * sin(2 * pi * (f0 * t + 0.5 * (f1 - f0) * t * t / span));
    }

    final q = 'diag-$run-${name.replaceAll('.', '-')}';
    final path = '${Directory.systemTemp.path}/neupod_diag/$q.wav';
    await File(path).parent.create(recursive: true);
    await audio.startPcmCapture(path, maxDuration: const Duration(seconds: 6));
    await audio.setQueue(q, [
      EngineItem(
        id: '$q:0',
        uri: await fixture(name, '$q-a.${name.split('.').last}'),
      ),
      EngineItem(
        id: '$q:1',
        uri: await fixture(name, '$q-b.${name.split('.').last}'),
      ),
    ]);
    await audio.play();
    await ended(q);
    final info = (await audio.stopPcmCapture())!;
    final marks = {for (final m in info.marks) m.itemId: m.frame};
    final bytes = await File(info.path).readAsBytes();
    final data = ByteData.sublistView(bytes, 44);
    final ch = info.channelCount;
    final frames = data.lengthInBytes ~/ (4 * ch);
    double at(int frame, int c) =>
        data.getFloat32((frame * ch + c) * 4, Endian.little);
    final start = marks['$q:0']!;
    final next = marks['$q:1']!;
    debugPrint(
      'DIAG $name run $run: capture ${info.sampleRate} Hz ${ch}ch '
      '$frames frames; marks ${marks.values.toList()}; copy length '
      '${next - start} (manifest $total)',
    );
    const block = 1024;
    var bad = 0;
    for (var b = 0; b + block <= total; b += block) {
      final y = [for (var i = 0; i < block; i++) ideal(b + i)];
      final x0 = [for (var i = 0; i < block; i++) at(start + b + i, 0)];
      final c0 = corr(x0, y);
      if (c0 >= 0.99) continue;
      bad++;
      var bestLag = 0;
      var best = c0;
      for (var lag = -64; lag <= 64; lag++) {
        if (start + b + lag < 0 || start + b + lag + block > frames) continue;
        final x = [for (var i = 0; i < block; i++) at(start + b + lag + i, 0)];
        final c = corr(x, y);
        if (c > best) {
          best = c;
          bestLag = lag;
        }
      }
      final rx = sqrt(x0.map((v) => v * v).reduce((a, b) => a + b) / block);
      final ry = sqrt(y.map((v) => v * v).reduce((a, b) => a + b) / block);
      final c1 = corr(
        [for (var i = 0; i < block; i++) at(start + b + i, 1)],
        [for (var i = 0; i < block; i++) ideal(b + i) / 2],
      );
      debugPrint(
        'DIAG $name run $run block $b: ch0 corr ${c0.toStringAsFixed(4)}, '
        'best lag $bestLag (${best.toStringAsFixed(4)}), level '
        '${(rx / ry).toStringAsFixed(3)}, ch1 corr ${c1.toStringAsFixed(4)}',
      );
    }
    debugPrint('DIAG $name run $run: $bad blocks under 0.99');
    await audio.clear();
  }

  for (var run = 1; run <= 3; run++) {
    testWidgets(
      'diagnose vorbis run $run',
      (tester) => diagnose('vorbis_44k_st.ogg', run),
    );
  }
  testWidgets(
    'diagnose opus (control)',
    (tester) => diagnose('opus_48k_st.opus', 1),
  );
}
