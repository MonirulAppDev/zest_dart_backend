import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

enum _ChatKind { greeting }

void main() {
  group('WebSocket routes, messages, and rejection of non-upgrade requests',
      () {
    test('rejects plain HTTP GET on ws route with 426 Upgrade Required',
        () async {
      final app = Zest(handleSignals: false);
      app.ws('/ws/echo', (ZestWebSocket socket, ZestRequest req) {});

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      final req = await client.get('127.0.0.1', app.port!, '/ws/echo');
      final res = await req.close();
      final body =
          jsonDecode(await utf8.decodeStream(res)) as Map<String, dynamic>;

      expect(res.statusCode, equals(HttpStatus.upgradeRequired));
      expect(res.headers.value(HttpHeaders.upgradeHeader), equals('websocket'));
      expect(body['code'], equals('UPGRADE_REQUIRED'));
    });

    test(
        'upgrades WebSocket and exchanges text, binary, and JSON frames cleanly',
        () async {
      final app = Zest(handleSignals: false);
      final closeCompleter = Completer<(int?, String?)>();

      app.group('/ws', (ZestRouteGroup group) {
        group.use((ZestRequest req, ZestNext next) {
          req.setValue('authUser', 'u-99');
          return next(req);
        });

        group.ws('/echo/:channel',
            (ZestWebSocket socket, ZestRequest req) async {
          socket.userId = req.getValue<String>('authUser');
          socket.metadata['channel'] = req.param('channel');

          // Simulate async setup before registering listeners to ensure
          // immediate incoming frames are buffered rather than dropped.
          await Future<void>.delayed(const Duration(milliseconds: 15));

          socket.onClose((int? code, String? reason) {
            if (!closeCompleter.isCompleted) {
              closeCompleter.complete((code, reason));
            }
          });

          socket.onText((String msg) {
            if (msg == 'json') {
              unawaited(socket.sendJson(<String, dynamic>{
                'user': socket.userId,
                'channel': socket.metadata['channel'],
                'kind': _ChatKind.greeting,
              }));
            } else {
              unawaited(socket.sendText('echo:$msg'));
            }
          });

          socket.onBinary((Uint8List bytes) {
            unawaited(socket.sendBinary(bytes.reversed.toList()));
          });
        });
      });

      await app.listen(port: 0);
      addTearDown(() => app.shutdown());

      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${app.port}/ws/echo/general',
      );
      final received = StreamIterator<dynamic>(ws);

      ws.add('hello');
      expect(await received.moveNext(), isTrue);
      expect(received.current, equals('echo:hello'));

      ws.add('json');
      expect(await received.moveNext(), isTrue);
      final decoded =
          jsonDecode(received.current as String) as Map<String, dynamic>;
      expect(decoded['user'], equals('u-99'));
      expect(decoded['channel'], equals('general'));
      expect(decoded['kind'], equals('greeting'));

      ws.add(Uint8List.fromList(<int>[1, 2, 3]));
      expect(await received.moveNext(), isTrue);
      expect(received.current, equals(<int>[3, 2, 1]));

      await ws.close(WebSocketStatus.normalClosure, 'bye');
      final closed = await closeCompleter.future;
      expect(closed.$1, equals(WebSocketStatus.normalClosure));
      expect(closed.$2, equals('bye'));
      await received.cancel();
    });
  });

  group('WebSocketRoomManager pub-sub and graceful shutdown', () {
    test(
        'joins rooms, broadcasts with optional exclude, and cleans up on disconnect',
        () async {
      final app = Zest(handleSignals: false);
      final manager = WebSocketRoomManager();
      app.registerSingleton<WebSocketRoomManager>(manager);

      final serverSockets = <String, ZestWebSocket>{};

      app.ws('/ws/chat/:roomId', (ZestWebSocket socket, ZestRequest req) {
        final roomId = req.param('roomId');
        final clientName = req.query('name') ?? socket.id;
        socket.userId = clientName;
        serverSockets[clientName] = socket;
        socket.joinRoom(roomId);

        socket.onText((String message) {
          unawaited(manager.broadcastToRoom(
            roomId,
            <String, dynamic>{'from': clientName, 'text': message},
            exclude: socket,
          ));
        });
      });

      await app.listen(port: 0);
      addTearDown(() => app.shutdown());

      final alice = await WebSocket.connect(
        'ws://127.0.0.1:${app.port}/ws/chat/lobby?name=alice',
      );
      final bob = await WebSocket.connect(
        'ws://127.0.0.1:${app.port}/ws/chat/lobby?name=bob',
      );
      final carol = await WebSocket.connect(
        'ws://127.0.0.1:${app.port}/ws/chat/vip?name=carol',
      );

      final aliceMsgs = <String>[];
      final bobMsgs = <String>[];
      final carolMsgs = <String>[];

      final aliceSub = alice.listen((dynamic d) => aliceMsgs.add(d as String));
      final bobSub = bob.listen((dynamic d) => bobMsgs.add(d as String));
      final carolSub = carol.listen((dynamic d) => carolMsgs.add(d as String));
      addTearDown(() async {
        await aliceSub.cancel();
        await bobSub.cancel();
        await carolSub.cancel();
      });

      // Wait briefly for all room joins to finish.
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(manager.clientCount, equals(3));
      expect(manager.roomClientCount('lobby'), equals(2));
      expect(manager.roomClientCount('vip'), equals(1));
      expect(serverSockets['alice']!.rooms, equals(<String>{'lobby'}));

      // Alice sends -> Bob receives, Alice (excluded) & Carol (other room) do not.
      alice.add('hi bob');
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(bobMsgs, hasLength(1));
      expect(
        jsonDecode(bobMsgs.single),
        equals(<String, dynamic>{'from': 'alice', 'text': 'hi bob'}),
      );
      expect(aliceMsgs, isEmpty);
      expect(carolMsgs, isEmpty);

      // broadcastAll reaches every room; excluding bob omits only bob.
      await manager.broadcastAll('announcement', exclude: serverSockets['bob']);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(aliceMsgs, equals(<String>['announcement']));
      expect(carolMsgs, equals(<String>['announcement']));
      expect(bobMsgs, hasLength(1));

      // Disconnect Carol -> vip room automatically pruned.
      await carol.close();
      await serverSockets['carol']!.done;
      expect(manager.roomClientCount('vip'), equals(0));
      expect(manager.roomNames.contains('vip'), isFalse);
      expect(manager.clientCount, equals(2));

      // Disconnect Alice & Bob cleanly.
      await alice.close();
      await bob.close();
      await Future.wait<void>(<Future<void>>[
        serverSockets['alice']!.done,
        serverSockets['bob']!.done,
      ]);
      expect(manager.roomCount, equals(0));
      expect(manager.clientCount, equals(0));
    });

    test('closes active WebSockets cleanly during app.shutdown()', () async {
      final app = Zest(
        config: ZestConfig(overrides: <String, String>{
          'SHUTDOWN_TIMEOUT_MS': '2000',
        }),
        handleSignals: false,
      );
      final manager = WebSocketRoomManager();
      app.registerSingleton<WebSocketRoomManager>(manager);

      app.ws('/ws/live', (ZestWebSocket socket, ZestRequest req) {
        socket.joinRoom('feed');
      });

      await app.listen(port: 0);
      final client = await WebSocket.connect(
        'ws://127.0.0.1:${app.port}/ws/live',
      );
      addTearDown(client.close);
      final done = Completer<void>();
      final sub = client.listen(
        (_) {},
        onDone: () {
          if (!done.isCompleted) {
            done.complete();
          }
        },
      );
      addTearDown(sub.cancel);

      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(manager.clientCount, equals(1));

      await app.shutdown();
      await done.future.timeout(const Duration(seconds: 2));

      expect(app.shutdownTimedOut, isFalse);
      expect(client.closeCode, equals(WebSocketStatus.goingAway));
      expect(manager.clientCount, equals(0));
      expect(manager.roomCount, equals(0));
    });
  });
}
