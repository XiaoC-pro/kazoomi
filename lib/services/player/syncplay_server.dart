// Minimal Syncplay-compatible host server used by kazoomi "一起看".
//
// Upstream Kazumi only ships a Syncplay *client* (syncplay.pl public servers).
// kazoomi adds a bundled host so a room can also run on the local network or
// inside virtual LAN providers such as the UU accelerator "通用联机房", where
// every participant shares one virtual segment and no public server exists.
//
// Protocol reference: https://syncplay.pl/about/protocol/

import 'dart:async';
import 'dart:convert';
import 'dart:io';

const String hostSyncplayProtocolVersion = '1.7.0';
const int defaultHostPort = 8999;

/// A network address the host can hand to other participants.
class HostAddress {
  const HostAddress({
    required this.address,
    required this.interfaceName,
    required this.isVirtualLan,
  });

  final String address;
  final String interfaceName;

  /// True for the addresses virtual LAN providers such as the UU accelerator
  /// hand out (198.18.0.0/15), which is what a "通用联机房" is reachable on.
  final bool isVirtualLan;

  String endpointOn(int port) => '$address:$port';

  String get label {
    if (isVirtualLan) {
      return '虚拟局域网 ($interfaceName)';
    }
    return interfaceName;
  }
}

/// Enumerates usable IPv4 addresses of this machine, virtual LAN first.
Future<List<HostAddress>> discoverHostAddresses() async {
  final List<HostAddress> addresses = [];
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
    for (final interface in interfaces) {
      for (final address in interface.addresses) {
        final String ip = address.address;
        if (ip.startsWith('169.254.')) {
          continue;
        }
        final bool virtual = ip.startsWith('198.18.') || ip.startsWith('198.19.');
        addresses.add(HostAddress(
          address: ip,
          interfaceName: interface.name,
          isVirtualLan: virtual,
        ));
      }
    }
  } catch (_) {}
  addresses.sort((a, b) {
    if (a.isVirtualLan != b.isVirtualLan) {
      return a.isVirtualLan ? -1 : 1;
    }
    return a.address.compareTo(b.address);
  });
  return addresses;
}

class _HostedClient {
  _HostedClient(this.socket);

  final Socket socket;
  String username = '';
  String roomName = '';
  bool joined = false;
  double lastLatencyCalculation = 0;
  DateTime? lastStateAt;
  /// Consecutive out-of-sync reports; two in a row are needed before this member
  /// may take the room clock over from whoever is playing.
  int driftStrikes = 0;
  String buffer = '';

  bool get isInRoom => username.isNotEmpty && roomName.isNotEmpty && joined;

  void send(Map<String, dynamic> message) {
    try {
      socket.write('${jsonEncode(message)}\r\n');
    } catch (_) {}
  }
}

class _HostedRoom {
  _HostedRoom(this.name);

  final String name;
  double position = 0;
  bool paused = true;
  DateTime updatedAt = DateTime.now();
  String setBy = '';
  String? fileName;
  double duration = 0;
  int size = 0;

  /// Guards against pause ping-pong: two clients that both believe the other
  /// one pressed pause would otherwise flip-flop the room several times a
  /// second, which shows up as "视频一直在被对方暂停".
  DateTime lastPauseFlipAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Whoever performed the last deliberate action (seek / pause / play) owns
  /// the room for a short window. Everyone has the same weight: the window
  /// belongs to the last actor, not to the host and not to the fastest link.
  /// Without it the newest "position report" always won, so a peer whose player
  /// lagged behind the seek dragged the room back and the person dragging the
  /// progress bar could never make it stick.
  String lastActor = '';
  DateTime lastActorAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Throttles redundant broadcasts (repeated identical State messages).
  DateTime lastBroadcastAt = DateTime.fromMillisecondsSinceEpoch(0);

  double positionAt(DateTime now) {
    if (paused) {
      return position;
    }
    final double delta = now.difference(updatedAt).inMilliseconds / 1000.0;
    final double value = position + delta;
    return value < 0 ? 0 : value;
  }

  void apply({
    required double newPosition,
    required bool newPaused,
    required String by,
  }) {
    if (newPaused != paused) {
      lastPauseFlipAt = DateTime.now();
    }
    position = newPosition < 0 ? 0 : newPosition;
    paused = newPaused;
    setBy = by;
    updatedAt = DateTime.now();
  }
}

/// Syncplay-compatible room server hosted by the app itself.
class HostedSyncplayServer {
  HostedSyncplayServer({this.port = defaultHostPort});

  final int port;
  ServerSocket? _listener;
  Timer? _ticker;
  final List<_HostedClient> _clients = [];
  final Map<String, _HostedRoom> _rooms = {};
  bool _stopped = true;

  bool get isRunning => _listener != null && !_stopped;

  /// Address to display as the one other participants should join.
  String? lastPrimaryAddress;

  Future<void> start() async {
    if (isRunning) {
      return;
    }
    _stopped = false;
    final server = await ServerSocket.bind(
      InternetAddress.anyIPv4,
      port,
      shared: true,
    );
    _listener = server;
    server.listen(
      _accept,
      onError: (_) {},
      cancelOnError: false,
    );
    _ticker = Timer.periodic(
      const Duration(milliseconds: 900),
      (_) => _tick(),
    );
  }

  Future<void> stop() async {
    if (_stopped) {
      return;
    }
    _stopped = true;
    _ticker?.cancel();
    _ticker = null;
    for (final client in List<_HostedClient>.of(_clients)) {
      try {
        await client.socket.close();
      } catch (_) {}
    }
    _clients.clear();
    _rooms.clear();
    final listener = _listener;
    _listener = null;
    try {
      await listener?.close();
    } catch (_) {}
  }

  void _accept(Socket socket) {
    if (_stopped) {
      try {
        socket.destroy();
      } catch (_) {}
      return;
    }
    final client = _HostedClient(socket);
    _clients.add(client);
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    socket.listen(
      (data) {
        client.buffer += utf8.decode(data, allowMalformed: true);
        _drainBuffer(client);
      },
      onError: (_) => _dropClient(client),
      onDone: () => _dropClient(client),
      cancelOnError: true,
    );
  }

  void _dropClient(_HostedClient client) {
    if (!_clients.remove(client)) {
      return;
    }
    final room = _rooms[client.roomName];
    if (room != null && client.username.isNotEmpty) {
      _sendToRoom(
        client.roomName,
        {
          'Set': {
            'user': {
              client.username: {
                'event': {'left': true},
              },
            },
          },
        },
        except: client,
      );
    }
    try {
      client.socket.destroy();
    } catch (_) {}
    if (room != null && !_clients.any((c) => c.roomName == room.name && c.joined)) {
      _rooms.remove(room.name);
    }
  }

  void _drainBuffer(_HostedClient client) {
    while (true) {
      final start = client.buffer.indexOf('{');
      if (start == -1) {
        client.buffer = '';
        return;
      }
      int depth = 0;
      int? end;
      for (int i = start; i < client.buffer.length; i++) {
        final String char = client.buffer[i];
        if (char == '{') {
          depth++;
        } else if (char == '}') {
          depth--;
          if (depth == 0) {
            end = i;
            break;
          }
        }
      }
      if (end == null) {
        client.buffer = client.buffer.substring(start);
        return;
      }
      final String payload = client.buffer.substring(start, end + 1);
      client.buffer = client.buffer.substring(end + 1);
      dynamic decoded;
      try {
        decoded = jsonDecode(payload);
      } catch (_) {
        continue;
      }
      if (decoded is Map<String, dynamic>) {
        _handleMessage(client, decoded);
      }
      if (!_clients.contains(client)) {
        return;
      }
    }
  }

  void _handleMessage(_HostedClient client, Map<String, dynamic> message) {
    if (message.containsKey('TLS')) {
      client.send({
        'TLS': {'startTLS': 'false'},
      });
      return;
    }
    if (message.containsKey('Hello')) {
      final dynamic hello = message['Hello'];
      if (hello is! Map) {
        return;
      }
      _handleHello(client, hello);
      return;
    }
    if (message.containsKey('State')) {
      final dynamic state = message['State'];
      if (state is Map) {
        _handleState(client, state);
      }
      return;
    }
    if (message.containsKey('Set')) {
      final dynamic set = message['Set'];
      if (set is Map) {
        _handleSet(client, set);
      }
      return;
    }
    if (message.containsKey('Chat')) {
      final String text = message['Chat'].toString();
      if (text.isEmpty || !client.isInRoom) {
        return;
      }
      _sendToRoom(client.roomName, {
        'Chat': {'username': client.username, 'message': text},
      });
    }
  }

  void _handleHello(_HostedClient client, Map<dynamic, dynamic> hello) {
    final String username = (hello['username'] ?? '').toString().trim();
    final dynamic room = hello['room'];
    final String roomName =
        room is Map ? (room['name'] ?? '').toString().trim() : '';
    if (username.isEmpty || roomName.isEmpty) {
      return;
    }
    client.username = username;
    client.roomName = roomName;
    final _HostedRoom hostedRoom =
        _rooms.putIfAbsent(roomName, () => _HostedRoom(roomName));

    client.send({
      'Hello': {
        'username': username,
        'room': {'name': roomName},
        'version': hostSyncplayProtocolVersion,
        'features': {
          'sharedPlaylists': true,
          'chat': true,
          'featureList': true,
          'readiness': true,
          'managedRooms': false,
        },
      },
    });

    String otherUser = '';
    for (final other in _clients) {
      if (identical(other, client) || other.roomName != roomName) {
        continue;
      }
      if (!other.joined) {
        continue;
      }
      if (otherUser.isEmpty) {
        otherUser = other.username;
      }
      other.send({
        'Set': {
          'user': {
            username: {
              'event': {'joined': true},
            },
          },
        },
      });
      client.send({
        'Set': {
          'user': {
            other.username: {
              'event': {'joined': true},
            },
          },
        },
      });
    }

    // Empty user means "you are alone in this room", which is what the client
    // uses to publish its own playing bangumi into the room.
    client.send({
      'Set': {
        'playlistIndex': {'user': otherUser},
      },
    });

    final String? fileName = hostedRoom.fileName;
    if (fileName != null && fileName.isNotEmpty) {
      client.send({
        'Set': {
          'user': {
            hostedRoom.setBy: {
              'file': {
                'name': fileName,
                'duration': hostedRoom.duration,
                'size': hostedRoom.size,
              },
            },
          },
        },
      });
    }

    client.send(_stateMessage(hostedRoom, client, DateTime.now(), doSeek: true));
  }

  void _handleSet(_HostedClient client, Map<dynamic, dynamic> set) {
    if (set.containsKey('ready')) {
      client.joined = true;
      return;
    }
    if (set.containsKey('file')) {
      final dynamic file = set['file'];
      if (file is Map && client.roomName.isNotEmpty) {
        final String name = (file['name'] ?? '').toString();
        final double duration = (file['duration'] as num?)?.toDouble() ?? 0;
        final int size = (file['size'] as num?)?.toInt() ?? 0;
        final room = _rooms.putIfAbsent(
          client.roomName,
          () => _HostedRoom(client.roomName),
        );
        room.fileName = name;
        room.duration = duration;
        room.size = size;
        room.setBy = client.username;
        _sendToRoom(
          client.roomName,
          {
            'Set': {
              'user': {
                client.username: {
                  'file': {'name': name, 'duration': duration, 'size': size},
                },
              },
            },
          },
          except: client,
        );
      }
    }
    if (set.containsKey('user')) {
      final dynamic user = set['user'];
      if (user is Map) {
        for (final entry in user.entries) {
          final dynamic details = entry.value;
          if (details is Map && details.containsKey('file')) {
            final dynamic file = details['file'];
            final room = _rooms[client.roomName];
            if (room != null && file is Map) {
              room.fileName = (file['name'] ?? '').toString();
              room.duration = (file['duration'] as num?)?.toDouble() ?? 0;
              room.size = (file['size'] as num?)?.toInt() ?? 0;
              room.setBy = entry.key.toString();
            }
          }
        }
      }
      return;
    }
    // `Set: { <roomName>: { room: {...}, event: { joined: true } } }`
    for (final entry in set.entries) {
      final dynamic value = entry.value;
      if (value is Map && value.containsKey('event')) {
        client.joined = true;
        _sendToRoom(
          client.roomName,
          {
            'Set': {
              'user': {
                client.username: {
                  'event': {'joined': true},
                },
              },
            },
          },
          except: client,
        );
      }
    }
  }

  void _handleState(_HostedClient client, Map<dynamic, dynamic> state) {
    final dynamic ping = state['ping'];
    if (ping is Map) {
      final dynamic latency = ping['clientLatencyCalculation'];
      if (latency is num) {
        client.lastLatencyCalculation = latency.toDouble();
      }
    }
    final room = _rooms[client.roomName];
    if (room == null || !client.isInRoom) {
      return;
    }
    final dynamic playstate = state['playstate'];
    if (playstate is! Map) {
      return;
    }
    client.lastStateAt = DateTime.now();
    final double position = (playstate['position'] as num?)?.toDouble() ?? 0;
    final bool heartbeat = playstate['heartbeat'] == true;
    // A heartbeat never carries pause intent; only a real action may flip the
    // room. Otherwise a peer whose player ignored a remote pause keeps pushing
    // "still playing" once a second and undoes the pause of the person who
    // pressed it.
    final bool paused =
        heartbeat ? room.paused : (playstate['paused'] as bool? ?? room.paused);
    final bool doSeek = playstate['doSeek'] as bool? ?? false;
    final DateTime now = DateTime.now();
    final double expected = room.positionAt(now);
    final bool pausedChanged = paused != room.paused;
    final bool isActor = doSeek || pausedChanged;

    if (pausedChanged &&
        now.difference(room.lastPauseFlipAt).inMilliseconds < 700) {
      // Someone just flipped the pause state; a flip in the opposite direction
      // arriving inside the echo window is the other player reacting to it, not
      // a fresh press. Ignoring it keeps the room from oscillating.
      return;
    }

    if (isActor) {
      // Deliberate seek / pause / play: apply immediately and hand this member
      // the room for the next moment.
      room.apply(newPosition: position, newPaused: paused, by: client.username);
      room.lastActor = client.username;
      room.lastActorAt = now;
      client.driftStrikes = 0;
      _broadcastState(room, doSeek: true);
      return;
    }

    // Plain position report.
    final bool drift = (position - expected).abs() > 1.0;
    if (!drift) {
      client.driftStrikes = 0;
      return;
    }
    if (now.difference(room.lastActorAt).inMilliseconds < 1500) {
      // The member who just acted is still settling (seek + buffer). Their
      // decision stands; a report from anyone else may not yank the room back.
      return;
    }
    // Two consecutive out-of-sync reports before taking the room over, so a
    // single jittery sample cannot steal control from whoever is playing.
    client.driftStrikes = client.driftStrikes + 1;
    if (client.driftStrikes < 2) {
      return;
    }
    client.driftStrikes = 0;
    room.apply(newPosition: position, newPaused: room.paused, by: client.username);
    _broadcastState(room);
  }

  void _tick() {
    if (_stopped) {
      return;
    }
    final DateTime now = DateTime.now();
    for (final room in List<_HostedRoom>.of(_rooms.values)) {
      final bool occupied =
          _clients.any((c) => c.roomName == room.name && c.joined);
      if (!occupied) {
        continue;
      }
      for (final client in _clients) {
        if (client.roomName != room.name || !client.joined) {
          continue;
        }
        // A member that stopped reporting while the room is *playing* gets a
        // forced seek so it lands back on the room clock. While the room is
        // paused, silence is the normal state - forcing a seek there made both
        // players keep re-seeking to the same frozen position, which surfaces
        // as "视频一直在被暂停".
        final DateTime? last = client.lastStateAt;
        final bool silent =
            last == null || now.difference(last).inMilliseconds > 2500;
        client.send(
            _stateMessage(room, client, now, doSeek: silent && !room.paused));
      }
    }
  }

  void _broadcastState(_HostedRoom room, {bool doSeek = false}) {
    final DateTime now = DateTime.now();
    if (!doSeek &&
        now.difference(room.lastBroadcastAt).inMilliseconds < 350) {
      return;
    }
    room.lastBroadcastAt = now;
    for (final client in _clients) {
      if (client.roomName != room.name || !client.joined) {
        continue;
      }
      client.send(_stateMessage(room, client, now, doSeek: doSeek));
    }
  }

  void _sendToRoom(
    String roomName,
    Map<String, dynamic> message, {
    _HostedClient? except,
  }) {
    for (final client in _clients) {
      if (client.roomName != roomName || client.joined == false) {
        continue;
      }
      if (except != null && identical(client, except)) {
        continue;
      }
      client.send(message);
    }
  }

  Map<String, dynamic> _stateMessage(
    _HostedRoom room,
    _HostedClient client,
    DateTime now, {
    bool doSeek = false,
  }) {
    return {
      'State': {
        'ping': {
          'clientRtt': 0.0,
          'serverRtt': 0.0,
          // Only echo a timestamp we actually received from this client. A
          // placeholder 0 makes the client compute an epoch-sized RTT, which
          // turns its forward-delay correction into hours and seeks straight to
          // the end of the episode.
          if (client.lastLatencyCalculation > 0)
            'clientLatencyCalculation': client.lastLatencyCalculation,
          'latencyCalculation': now.millisecondsSinceEpoch / 1000.0,
        },
        'playstate': {
          'position': room.positionAt(now),
          'paused': room.paused,
          'doSeek': doSeek,
          'setBy': room.setBy,
        },
      },
    };
  }
}
