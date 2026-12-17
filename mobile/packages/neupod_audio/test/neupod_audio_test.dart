// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod_audio/neupod_audio.dart';
import 'package:neupod_audio/src/messages.g.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Answers every host call on [channel] as the native side would, and
  /// records the arguments.
  List<Object?> recordHostCalls(String method, [Object? reply]) {
    final received = <Object?>[];
    messenger.setMockMessageHandler(
      'dev.flutter.pigeon.neupod_audio.AudioHostApi.$method',
      (message) async {
        received.add(AudioHostApi.pigeonChannelCodec.decodeMessage(message));
        return AudioHostApi.pigeonChannelCodec.encodeMessage([reply]);
      },
    );
    return received;
  }

  test('commands reach the host API with their arguments', () async {
    final audio = NeupodAudio();
    final setQueue = recordHostCalls('setQueue');
    final seek = recordHostCalls('seekTo');
    final skip = recordHostCalls('skipTo');

    await audio.setQueue(
      'q1',
      [EngineItem(id: '1:0', uri: 'content://a', title: 'A')],
      startIndex: 0,
      startPositionMs: 500,
    );
    await audio.seekTo(1200);
    await audio.skipTo(1);

    final args = setQueue.single! as List<Object?>;
    expect(args[0], 'q1');
    final items = (args[1]! as List<Object?>).cast<EngineItem>();
    expect(items.single.uri, 'content://a');
    expect(items.single.title, 'A');
    expect(args.sublist(2), [0, 500]);
    expect(seek.single, [1200]);
    expect(skip.single, [1]);
    await audio.dispose();
  });

  test('getState returns the engine snapshot', () async {
    final audio = NeupodAudio();
    recordHostCalls(
      'getState',
      EngineEvent(
        status: EngineStatus.ready,
        playWhenReady: true,
        isPlaying: true,
        queueId: 'q1',
        positionMs: 42,
        queueLength: 1,
        index: 0,
        itemId: '1:0',
        skipsUnplayable: true,
        startCount: 7,
        round: 2,
        repeatMode: EngineRepeatMode.all,
        output: EngineOutput(
          route: EngineRoute.usb,
          name: 'DAC',
          sampleRate: 96000,
          bitDepth: 24,
        ),
      ),
    );
    final state = await audio.getState();
    expect(state.status, EngineStatus.ready);
    expect(state.positionMs, 42);
    expect(state.itemId, '1:0');
    expect(state.queueId, 'q1');
    expect(state.isPlaying, isTrue);
    expect(state.skipsUnplayable, isTrue);
    expect(state.startCount, 7);
    expect(state.round, 2);
    expect(state.repeatMode, EngineRepeatMode.all);
    expect(state.output.route, EngineRoute.usb);
    expect(state.output.name, 'DAC');
    expect(state.output.sampleRate, 96000);
    expect(state.output.bitDepth, 24);
    expect(state.stopReason, isNull);
    await audio.dispose();
  });

  test('the stop reason crosses the channel', () async {
    final audio = NeupodAudio();
    recordHostCalls(
      'getState',
      EngineEvent(
        status: EngineStatus.idle,
        playWhenReady: false,
        isPlaying: false,
        queueId: 'q1',
        positionMs: 0,
        queueLength: 2,
        index: 1,
        skipsUnplayable: true,
        startCount: 3,
        round: 0,
        repeatMode: EngineRepeatMode.off,
        stopReason: EngineStopReason.nextAtEnd,
        output: EngineOutput(route: EngineRoute.speaker),
      ),
    );
    final state = await audio.getState();
    expect(state.status, EngineStatus.idle);
    expect(state.stopReason, EngineStopReason.nextAtEnd);
    await audio.dispose();
  });

  test('queue edits and modes reach the host API', () async {
    final audio = NeupodAudio();
    final insert = recordHostCalls('insert');
    final remove = recordHostCalls('remove');
    final move = recordHostCalls('move');
    final range = recordHostCalls('removeRange');
    final clear = recordHostCalls('clear');
    final repeat = recordHostCalls('setRepeatMode');
    final round = recordHostCalls('setNextRound');
    final gapless = recordHostCalls('setGapless');

    await audio.insert(1, [
      EngineItem(id: 'q:5', uri: 'file:///b', trackId: 't'),
    ]);
    await audio.remove(2);
    await audio.move(0, 3, expectedItemId: 'q:1', expectedRound: 4);
    await audio.removeRange(1, 3, expectedItemId: 'q:0', expectedRound: 0);
    await audio.clear();
    await audio.setRepeatMode(EngineRepeatMode.one);
    await audio.setNextRound(0, ['q:1', 'q:0']);
    await audio.setNextRound(3, null);
    await audio.setGapless(false);

    final inserted = insert.single! as List<Object?>;
    expect(inserted[0], 1);
    final item = (inserted[1]! as List<Object?>).cast<EngineItem>().single;
    expect(item.id, 'q:5');
    expect(item.trackId, 't');
    expect(inserted.sublist(2), [null, null], reason: 'no guard');
    expect(remove.single, [2, null, null]);
    expect(move.single, [0, 3, 'q:1', 4]);
    expect(range.single, [1, 3, 'q:0', 0]);
    expect(clear, hasLength(1));
    expect(repeat.single, [EngineRepeatMode.one]);
    expect(round, [
      [
        0,
        ['q:1', 'q:0'],
      ],
      [3, null],
    ]);
    expect(gapless.single, [false]);
    await audio.dispose();
  });

  test('getQueue returns the engine queue', () async {
    final audio = NeupodAudio();
    recordHostCalls(
      'getQueue',
      EngineQueue(
        queueId: 'q1',
        items: [
          EngineItem(id: 'q1:0', uri: 'content://a', trackId: 'a'),
          EngineItem(id: 'q1:3', uri: 'content://b', trackId: 'b'),
        ],
        index: 1,
        round: 1,
        repeatMode: EngineRepeatMode.all,
        gapless: true,
      ),
    );
    final q = await audio.getQueue();
    expect(q.queueId, 'q1');
    expect(q.items.map((i) => i.id), ['q1:0', 'q1:3']);
    expect(q.items.map((i) => i.trackId), ['a', 'b']);
    expect(q.index, 1);
    expect(q.round, 1);
    expect(q.repeatMode, EngineRepeatMode.all);
    expect(q.gapless, isTrue);
    await audio.dispose();
  });

  test('PCM capture start and stop reach the host in a debug build', () async {
    final audio = NeupodAudio();
    final start = recordHostCalls('startPcmCapture');
    recordHostCalls(
      'stopPcmCapture',
      PcmCapture(
        path: '/tmp/x.wav',
        sampleRate: 44100,
        channelCount: 2,
        bitsPerSample: 32,
        isFloat: true,
        frameCount: 88200,
        marks: [
          PcmCaptureMark(itemId: 'q:0', frame: 0),
          PcmCaptureMark(itemId: 'q:1', frame: 44100),
        ],
        dropouts: [22050],
      ),
    );
    await audio.startPcmCapture(
      '/tmp/x.wav',
      maxDuration: const Duration(seconds: 2),
    );
    final capture = await audio.stopPcmCapture();
    expect(start.single, ['/tmp/x.wav', 2000, true]);
    // A capture kept only for its dropouts lets the engine end as usual.
    await audio.startPcmCapture(
      '/tmp/y.wav',
      maxDuration: const Duration(seconds: 1),
      holdAtEnd: false,
    );
    expect(start.last, ['/tmp/y.wav', 1000, false]);
    expect(capture!.frameCount, 88200);
    expect(capture.isFloat, isTrue);
    expect(capture.marks.map((m) => (m.itemId, m.frame)), [
      ('q:0', 0),
      ('q:1', 44100),
    ]);
    expect(capture.dropouts, [22050]);
    await audio.dispose();
  });

  test('stopPcmCapture with none running is null', () async {
    final audio = NeupodAudio();
    recordHostCalls('stopPcmCapture');
    expect(await audio.stopPcmCapture(), isNull);
    await audio.dispose();
  });

  test('native events arrive on the events stream, in order', () async {
    final audio = NeupodAudio();
    final received = <EngineEvent>[];
    final sub = audio.events.listen(received.add);

    Future<void> send(int positionMs) => messenger.handlePlatformMessage(
      'dev.flutter.pigeon.neupod_audio.AudioFlutterApi.onEvent',
      AudioHostApi.pigeonChannelCodec.encodeMessage([
        EngineEvent(
          status: EngineStatus.ready,
          playWhenReady: true,
          isPlaying: true,
          positionMs: positionMs,
          queueLength: 1,
          skipsUnplayable: false,
          startCount: 0,
          round: 0,
          repeatMode: EngineRepeatMode.off,
          output: EngineOutput(route: EngineRoute.unknown),
        ),
      ]),
      (_) {},
    );
    await send(1);
    await send(2);
    await pumpEventQueue();

    expect(received.map((e) => e.positionMs), [1, 2]);
    await sub.cancel();
    await audio.dispose();
  });

  test('disposing an older instance keeps the newer one receiving', () async {
    final old = NeupodAudio();
    final current = NeupodAudio();
    await old.dispose();
    final received = <EngineEvent>[];
    final sub = current.events.listen(received.add);
    await messenger.handlePlatformMessage(
      'dev.flutter.pigeon.neupod_audio.AudioFlutterApi.onEvent',
      AudioHostApi.pigeonChannelCodec.encodeMessage([
        EngineEvent(
          status: EngineStatus.idle,
          playWhenReady: false,
          isPlaying: false,
          positionMs: 0,
          queueLength: 0,
          skipsUnplayable: false,
          startCount: 0,
          round: 0,
          repeatMode: EngineRepeatMode.off,
          output: EngineOutput(route: EngineRoute.unknown),
        ),
      ]),
      (_) {},
    );
    await pumpEventQueue();
    expect(received, hasLength(1));
    await sub.cancel();
    await current.dispose();
  });

  test('a host error surfaces as a PlatformException', () async {
    final audio = NeupodAudio();
    messenger.setMockMessageHandler(
      'dev.flutter.pigeon.neupod_audio.AudioHostApi.play',
      (_) async => AudioHostApi.pigeonChannelCodec.encodeMessage([
        'detached',
        'The audio engine is not attached',
        null,
      ]),
    );
    await expectLater(audio.play(), throwsA(isA<PlatformException>()));
    await audio.dispose();
  });
}
