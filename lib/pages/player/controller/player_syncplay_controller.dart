// ignore_for_file: library_private_types_in_public_api

import 'dart:async';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/pages/player/controller/player_models.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/player/syncplay_client.dart';
import 'package:kazumi/services/player/syncplay_endpoint.dart';
import 'package:kazumi/services/player/syncplay_server.dart';
import 'package:kazumi/utils/async_session.dart';
import 'package:mobx/mobx.dart';

part 'player_syncplay_controller.g.dart';

class PlayerSyncPlayController = _PlayerSyncPlayController
    with _$PlayerSyncPlayController;

abstract class _PlayerSyncPlayController with Store {
  _PlayerSyncPlayController({
    required this.bangumiId,
    required this.currentEpisode,
    required this.currentRoad,
    required this.playing,
    required this.currentPosition,
    required this.playerPosition,
    required this.duration,
    required this.pause,
    required this.play,
    required this.seek,
  });

  final int Function() bangumiId;
  final int Function() currentEpisode;
  final int Function() currentRoad;
  final bool Function() playing;
  final Duration Function() currentPosition;
  final Duration Function() playerPosition;
  final Duration Function() duration;
  final Future<void> Function({bool enableSync}) pause;
  final Future<void> Function({bool enableSync}) play;
  final Future<void> Function(Duration duration, {bool enableSync}) seek;

  /// Set before the socket opens and cleared on teardown, so unlike
  /// [syncplayRoom] it also covers the window where the connection is still
  /// being established.
  @observable
  SyncplayClient? syncplayController;
  final AsyncSessionOwner _connectionSessions = AsyncSessionOwner();
  @observable
  String syncplayRoom = '';
  @observable
  int syncplayClientRtt = 0;

  bool get hasSession => syncplayController != null;

  final StreamController<SyncPlayChatMessage> _chatStreamController =
      StreamController<SyncPlayChatMessage>.broadcast();

  Stream<SyncPlayChatMessage> get chatStream => _chatStreamController.stream;

  void emitChatMessage({
    required String username,
    required String message,
    required bool fromRemote,
  }) {
    if (_chatStreamController.isClosed) {
      return;
    }
    _chatStreamController.add(SyncPlayChatMessage(
      username: username,
      message: message,
      fromRemote: fromRemote,
    ));
  }

  final StreamController<List<String>> _membersController =
      StreamController<List<String>>.broadcast();
  final List<String> _members = <String>[];

  /// Users known to be in the room, local user first.
  Stream<List<String>> get membersStream => _membersController.stream;

  List<String> get members => List<String>.unmodifiable(_members);

  void _emitMembers() {
    if (_membersController.isClosed) {
      return;
    }
    _membersController.add(List<String>.unmodifiable(_members));
  }

  void _setMembers(Iterable<String> names) {
    _members
      ..clear()
      ..addAll(names.where((name) => name.isNotEmpty).toSet());
    _emitMembers();
  }

  void _addMember(String name) {
    if (name.isEmpty || _members.contains(name)) {
      return;
    }
    _members.add(name);
    _emitMembers();
  }

  void _removeMember(String name) {
    if (_members.remove(name)) {
      _emitMembers();
    }
  }

  /// Bundled room server used when no public Syncplay server is reachable
  /// (LAN or a virtual LAN room such as the UU accelerator "通用联机房").
  HostedSyncplayServer? _hostedServer;
  String? _hostedEndpoint;
  List<HostAddress> _hostedAddresses = const <HostAddress>[];

  bool get isHostingServer => _hostedServer?.isRunning ?? false;

  int get hostedServerPort => _hostedServer?.port ?? defaultHostPort;

  /// `host:port` other participants have to enter on their side.
  String? get hostedEndpoint => _hostedEndpoint;

  List<HostAddress> get hostedAddresses => _hostedAddresses;

  /// Starts the bundled server and returns the endpoint to connect to.
  Future<String?> startHostServer({int port = defaultHostPort}) async {
    await stopHostServer();
    final server = HostedSyncplayServer(port: port);
    try {
      await server.start();
    } catch (e) {
      KazumiLogger().e('SyncPlay: host server start failed', error: e);
      KazumiDialog.showToast(
        message: 'SyncPlay: 本机开房失败 $e',
        duration: const Duration(seconds: 5),
      );
      return null;
    }
    _hostedServer = server;
    _hostedAddresses = await discoverHostAddresses();
    final addresses = _hostedAddresses;
    _hostedEndpoint = addresses.isEmpty
        ? '127.0.0.1:$port'
        : addresses.first.endpointOn(port);
    KazumiLogger().i('SyncPlay: hosting room server on $_hostedEndpoint');
    return _hostedEndpoint;
  }

  Future<void> stopHostServer() async {
    final server = _hostedServer;
    _hostedServer = null;
    _hostedEndpoint = null;
    _hostedAddresses = const <HostAddress>[];
    await server?.stop();
  }

  Future<void> createRoom(
      String room,
      String username,
      Future<void> Function(int episode, {int currentRoad, int offset})
          changeEpisode) async {
    if (_connectionSessions.isClosed) {
      return;
    }
    final session = _connectionSessions.begin();
    final previousClient = syncplayController;
    syncplayController = null;
    syncplayRoom = '';
    syncplayClientRtt = 0;
    await previousClient?.disconnect();
    if (session.isStale) {
      return;
    }
    final String syncPlayEndPoint =
        GStorage.getSetting(SettingsKeys.syncPlayEndPoint);
    KazumiLogger().i('SyncPlay: connecting to $syncPlayEndPoint');
    final parsed = parseSyncPlayEndPoint(syncPlayEndPoint);
    if (parsed == null) {
      KazumiDialog.showToast(
        message: 'SyncPlay: 服务器地址不合法 $syncPlayEndPoint',
      );
      KazumiLogger().e('SyncPlay: invalid server address $syncPlayEndPoint');
      return;
    }
    final enableTLS = isOfficialSyncPlayEndPoint(parsed);
    final client = SyncplayClient(host: parsed.host, port: parsed.port);
    syncplayController = client;
    try {
      await client.connect(enableTLS: enableTLS);
      if (!_isCurrentConnection(session, client)) {
        await client.disconnect();
        return;
      }
      KazumiLogger().i('SyncPlay: connected to ${parsed.host}:${parsed.port}');
      client.onGeneralMessage.listen(
        null,
        onError: (error) {
          if (!_isCurrentConnection(session, client)) {
            return;
          }
          final message =
              error is SyncplayException ? error.message : error.toString();
          KazumiLogger().e('SyncPlay: error $message', error: error);
          if (error is SyncplayConnectionException) {
            exitRoom();
            KazumiDialog.showToast(
              message: 'SyncPlay: 同步中断 $message',
              duration: const Duration(seconds: 5),
              showActionButton: true,
              actionLabel: '重新连接',
              onActionPressed: () => createRoom(room, username, changeEpisode),
            );
          }
        },
      );
      client.onRoomMessage.listen(
        (message) {
          if (!_isCurrentConnection(session, client)) {
            return;
          }
          if (message['type'] == 'init') {
            final String other = (message['username'] ?? '').toString();
            _setMembers([
              if (other.isNotEmpty) other,
              username,
            ]);
            if (message['username'] == '') {
              KazumiDialog.showToast(
                  message: 'SyncPlay: 您是当前房间中的唯一用户',
                  duration: const Duration(seconds: 5));
              setPlayingBangumi();
            } else {
              KazumiDialog.showToast(
                  message:
                      'SyncPlay: 您不是当前房间中的唯一用户, 当前以用户 ${message['username']} 进度为准');
            }
          }
          if (message['type'] == 'left') {
            _removeMember((message['username'] ?? '').toString());
            KazumiDialog.showToast(
                message: 'SyncPlay: ${message['username']} 离开了房间',
                duration: const Duration(seconds: 5));
          }
          if (message['type'] == 'joined') {
            _addMember((message['username'] ?? '').toString());
            KazumiDialog.showToast(
                message: 'SyncPlay: ${message['username']} 加入了房间',
                duration: const Duration(seconds: 5));
          }
        },
      );
      client.onFileChangedMessage.listen(
        (message) {
          if (!_isCurrentConnection(session, client)) {
            return;
          }
          KazumiLogger().i(
              'SyncPlay: file changed by ${message['setBy']}: ${message['name']}');
          RegExp regExp = RegExp(r'(\d+)\[(\d+)\]');
          Match? match = regExp.firstMatch(message['name']);
          if (match != null) {
            int bangumiID = int.tryParse(match.group(1) ?? '0') ?? 0;
            int episode = int.tryParse(match.group(2) ?? '0') ?? 0;
            if (bangumiID != 0 && episode != 0 && episode != currentEpisode()) {
              KazumiDialog.showToast(
                  message:
                      'SyncPlay: ${message['setBy'] ?? 'unknown'} 切换到第 $episode 话',
                  duration: const Duration(seconds: 3));
              changeEpisode(episode, currentRoad: currentRoad());
            }
          }
        },
      );
      client.onChatMessage.listen(
        (message) {
          if (!_isCurrentConnection(session, client)) {
            return;
          }
          final String sender = (message['username'] ?? '').toString();
          final String text = (message['message'] ?? '').toString();
          final bool fromRemote = message['username'] != username;

          emitChatMessage(
            username: sender,
            message: text,
            fromRemote: fromRemote,
          );
        },
        onError: (error) {
          if (!_isCurrentConnection(session, client)) {
            return;
          }
          final message =
              error is SyncplayException ? error.message : error.toString();
          KazumiLogger().e('SyncPlay: error $message', error: error);
        },
      );
      client.onPositionChangedMessage.listen(
        (message) {
          if (!_isCurrentConnection(session, client)) {
            return;
          }
          syncplayClientRtt = (message['clientRtt'].toDouble() * 1000).toInt();
          KazumiLogger().i(
              'SyncPlay: position changed by ${message['setBy']}: [${DateTime.now().millisecondsSinceEpoch / 1000.0}] calculatedPosition ${message['calculatedPositon']} position: ${message['position']} doSeek: ${message['doSeek']} paused: ${message['paused']} clientRtt: ${message['clientRtt']} serverRtt: ${message['serverRtt']} fd: ${message['fd']}');
          if (message['paused'] != !playing()) {
            if (message['paused']) {
              if (message['position'] != 0) {
                KazumiDialog.showToast(
                    message: 'SyncPlay: ${message['setBy'] ?? 'unknown'} 暂停了播放',
                    duration: const Duration(seconds: 3));
                _lastRemoteApplyAt = DateTime.now();
                pause(enableSync: false);
              }
            } else {
              if (message['position'] != 0) {
                KazumiDialog.showToast(
                    message: 'SyncPlay: ${message['setBy'] ?? 'unknown'} 开始了播放',
                    duration: const Duration(seconds: 3));
                _lastRemoteApplyAt = DateTime.now();
                play(enableSync: false);
              }
            }
          }
          final int totalMs = duration().inMilliseconds;
          final int rawTargetMs =
              (message['calculatedPositon'].toDouble() * 1000).toInt();
          // Never trust an out-of-range target: a corrupt forward delay used to
          // seek past the end of the episode, which auto-advanced to the next
          // one and looked like the progress bar being dragged to the end.
          final int targetMs =
              rawTargetMs < 0 ? 0 : (rawTargetMs > totalMs ? totalMs : rawTargetMs);
          if ((((playerPosition().inMilliseconds - targetMs).abs() > 700) ||
                  message['doSeek']) &&
              totalMs > 0 &&
              // A room that has not reported a position yet (fresh host room,
              // paused at 0) must not drag an already-playing local episode
              // back to the beginning.
              !(rawTargetMs <= 0 && !(message['doSeek'] ?? false))) {
            KazumiLogger().i(
                'SyncPlay: correcting drift ${playerPosition().inMilliseconds - targetMs}ms (raw ${rawTargetMs}ms of $totalMs ms)');
            _lastRemoteApplyAt = DateTime.now();
            seek(Duration(milliseconds: targetMs), enableSync: false);
          }
        },
      );
      await client.joinRoom(room, username);
      if (!_isCurrentConnection(session, client)) {
        await client.disconnect();
        return;
      }
      syncplayRoom = room;
      _setMembers([username]);
      _startStateTicker(session, client);
    } catch (e) {
      KazumiLogger().e('SyncPlay: error', error: e);
      if (!_isCurrentConnection(session, client)) {
        await client.disconnect();
        return;
      }
      syncplayController = null;
      syncplayRoom = '';
      syncplayClientRtt = 0;
      await client.disconnect();
      final message = e is SyncplayException ? e.message : e.toString();
      KazumiDialog.showToast(
        message: 'SyncPlay: 连接失败 $message',
        duration: const Duration(seconds: 5),
      );
    }
  }

  Timer? _stateTicker;

  /// Timestamp of the last state we applied *because the room told us to*.
  /// Right after a remote pause/seek the local player is still settling, so the
  /// ticker stays quiet for a moment instead of pushing our half-applied state
  /// back into the room (that push is what used to bounce "暂停" back and forth).
  DateTime _lastRemoteApplyAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Pushes the *local* playback position to the room once a second while
  /// playing. Upstream only echoed the room position back on every incoming
  /// State, so a client whose own player drifted (buffering, slow seek) never
  /// told anyone: the room clock stayed self-consistent and the two screens
  /// could sit tens of seconds apart. Reporting the real position lets both the
  /// bundled server and a public Syncplay server correct us.
  void _startStateTicker(AsyncSession session, SyncplayClient client) {
    _stateTicker?.cancel();
    _stateTicker = Timer.periodic(const Duration(milliseconds: 1000), (timer) {
      if (!_isCurrentConnection(session, client)) {
        timer.cancel();
        return;
      }
      if (!playing()) {
        return;
      }
      if (DateTime.now().difference(_lastRemoteApplyAt).inMilliseconds < 1200) {
        return;
      }
      setCurrentPosition();
      _runBestEffortSync(() => client.sendSyncPlaySyncRequest(heartbeat: true));
    });
  }

  void _stopStateTicker() {
    _stateTicker?.cancel();
    _stateTicker = null;
  }

  bool _isCurrentConnection(AsyncSession session, SyncplayClient client) {
    return session.isActive && identical(syncplayController, client);
  }

  void setCurrentPosition({bool? forceSyncPlaying, double? forceSyncPosition}) {
    if (syncplayController == null) {
      return;
    }
    forceSyncPlaying ??= playing();
    syncplayController!.setPaused(!forceSyncPlaying);
    syncplayController!.setPosition((forceSyncPosition ??
        (((currentPosition().inMilliseconds - playerPosition().inMilliseconds)
                    .abs() >
                2000)
            ? currentPosition().inMilliseconds.toDouble() / 1000
            : playerPosition().inMilliseconds.toDouble() / 1000)));
  }

  Future<void> setPlayingBangumi(
      {bool? forceSyncPlaying, double? forceSyncPosition}) async {
    final client = syncplayController;
    if (client == null) {
      return;
    }
    await _runBestEffortSync(() async {
      await client.setSyncPlayPlaying(
          "${bangumiId()}[${currentEpisode()}]", 10800, 220514438);
      if (!identical(syncplayController, client)) {
        return;
      }
      setCurrentPosition(
          forceSyncPlaying: forceSyncPlaying,
          forceSyncPosition: forceSyncPosition);
      await client.sendSyncPlaySyncRequest(doSeek: null);
    });
  }

  Future<void> requestSync({bool? doSeek}) async {
    final client = syncplayController;
    if (client == null) {
      return;
    }
    await _runBestEffortSync(
        () => client.sendSyncPlaySyncRequest(doSeek: doSeek));
  }

  Future<void> sendChatMessage(String message) async {
    final client = syncplayController;
    if (client == null) {
      return;
    }
    await _runBestEffortSync(() => client.sendChatMessage(message));
  }

  Future<void> _runBestEffortSync(Future<void> Function() operation) async {
    try {
      await operation();
    } on SyncplayConnectionException {
      // Socket handlers report active connection failures.
    }
  }

  @action
  Future<void> exitRoom() async {
    _stopStateTicker();
    _connectionSessions.cancel();
    final controller = syncplayController;
    syncplayController = null;
    syncplayRoom = '';
    syncplayClientRtt = 0;
    _setMembers(const []);
    await stopHostServer();
    if (controller == null) {
      return;
    }
    await controller.disconnect();
  }

  Future<void> dispose() async {
    _stopStateTicker();
    _connectionSessions.close();
    await exitRoom();
    await _chatStreamController.close();
    await _membersController.close();
  }
}
