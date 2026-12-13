import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_mobx/flutter_mobx.dart';

import 'package:kazumi/bean/dialog/adaptive_bottom_sheet.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/bean/widget/loading_indicator.dart';
import 'package:kazumi/bean/widget/tonal_card.dart';
import 'package:kazumi/pages/player/controller/player_syncplay_controller.dart';
import 'package:kazumi/pages/player/player_controller.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/player/syncplay_endpoint.dart';
import 'package:kazumi/services/storage/storage.dart';

/// One line in the watch party chat, mirroring the Syncplay chat stream.
class _PartyMessage {
  const _PartyMessage({
    required this.username,
    required this.text,
    required this.isSelf,
  });

  final String username;
  final String text;
  final bool isSelf;
}

/// "一起看" tab of the player side panel.
///
/// Wraps the Syncplay room that ships with Kazumi: the panel hosts the room
/// lifecycle (server, nickname, room number), the member list and the chat, so
/// the feature no longer hides behind the player overflow menu.
class PlayerWatchPartyPanel extends StatefulWidget {
  const PlayerWatchPartyPanel({
    super.key,
    required this.playerController,
    required this.changeEpisode,
  });

  final PlayerController playerController;
  final Future<void> Function(int episode, {int currentRoad, int offset})
      changeEpisode;

  @override
  State<PlayerWatchPartyPanel> createState() => PlayerWatchPartyPanelState();
}

class PlayerWatchPartyPanelState extends State<PlayerWatchPartyPanel> {
  static final Random _random = Random();
  static const List<String> _publicServers = [
    'syncplay.pl:8999',
    'syncplay.pl:8996',
  ];

  /// Sentinel for the bundled server ("本机开房").
  static const String _hostModeOption = 'host://local';

  final TextEditingController _nicknameController = TextEditingController();
  final TextEditingController _roomController = TextEditingController();
  final TextEditingController _chatController = TextEditingController();
  final ScrollController _chatScrollController = ScrollController();
  final FocusNode _chatFocus = FocusNode(debugLabel: 'watch party chat');

  StreamSubscription<List<String>>? _membersSubscription;
  StreamSubscription<SyncPlayChatMessage>? _chatSubscription;

  final List<_PartyMessage> _messages = <_PartyMessage>[];
  List<String> _members = const <String>[];

  late String _endpoint;
  bool _hostMode = false;
  bool _startingHost = false;
  String? _hostEndpoint;
  bool _probingHost = false;
  String? _probeResult;

  PlayerSyncPlayController get _syncplay => widget.playerController.syncplay;

  @override
  void initState() {
    super.initState();
    _endpoint = GStorage.getSetting<String>(SettingsKeys.syncPlayEndPoint);
    final String savedName =
        GStorage.getSetting<String>(SettingsKeys.syncPlayUserName);
    _nicknameController.text =
        savedName.isEmpty ? _randomUserName() : savedName;
    _roomController.text = _randomRoomNumber();
    _members = _syncplay.members;
    _membersSubscription = _syncplay.membersStream.listen((members) {
      if (!mounted) {
        return;
      }
      setState(() => _members = members);
    });
    _chatSubscription = _syncplay.chatStream.listen((message) {
      if (!mounted) {
        return;
      }
      setState(() {
        _messages.add(_PartyMessage(
          username: message.username,
          text: message.message,
          isSelf: !message.fromRemote,
        ));
      });
      _scrollChatToBottom();
    });
    if (_syncplay.isHostingServer) {
      _hostMode = true;
      _hostEndpoint = _syncplay.hostedEndpoint;
    }
  }

  @override
  void dispose() {
    _membersSubscription?.cancel();
    _chatSubscription?.cancel();
    _nicknameController.dispose();
    _roomController.dispose();
    _chatController.dispose();
    _chatScrollController.dispose();
    _chatFocus.dispose();
    super.dispose();
  }

  static String _randomRoomNumber() =>
      List.generate(8, (_) => _random.nextInt(10)).join();

  static String _randomUserName() {
    const String consonants = 'bcdfghjklmnpqrstvwxyz';
    const String vowels = 'aeiou';
    final StringBuffer buffer = StringBuffer();
    for (int i = 0; i < 3; i++) {
      buffer.write(consonants[_random.nextInt(consonants.length)]);
      buffer.write(vowels[_random.nextInt(vowels.length)]);
    }
    final String name = buffer.toString();
    return name[0].toUpperCase() + name.substring(1);
  }

  void _scrollChatToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScrollController.hasClients) {
        return;
      }
      _chatScrollController.jumpTo(
        _chatScrollController.position.maxScrollExtent,
      );
    });
  }

  Future<void> _copy(String value) async {
    if (value.isEmpty) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) {
      return;
    }
    KazumiDialog.showToast(message: '已复制 $value');
  }

  String _serverLabel() {
    if (_hostMode) {
      return '本机开房 · ${_hostEndpoint ?? '分配地址中'}';
    }
    return _endpoint;
  }

  Future<void> _pickServer() async {
    final String? selected = await showAdaptiveBottomSheet<String>(
      context: context,
      maxHeightFactor: 0.8,
      compactLandscapeMaxHeightFactor: 0.95,
      builder: (context) => _ServerPickerSheet(
        currentEndpoint: _hostMode ? _hostModeOption : _endpoint,
        publicServers: _publicServers,
        hostModeOption: _hostModeOption,
      ),
    );
    if (selected == null || !mounted) {
      return;
    }
    if (selected == _hostModeOption) {
      await _enableHostMode();
      return;
    }
    if (_syncplay.isHostingServer) {
      await _syncplay.stopHostServer();
    }
    setState(() {
      _hostMode = false;
      _hostEndpoint = null;
      _endpoint = selected;
    });
    GStorage.putSetting<String>(SettingsKeys.syncPlayEndPoint, selected);
  }

  Future<void> _enableHostMode() async {
    setState(() {
      _hostMode = true;
      _startingHost = true;
    });
    final String? endpoint = await _syncplay.startHostServer();
    if (!mounted) {
      return;
    }
    setState(() {
      _startingHost = false;
      _hostEndpoint = endpoint;
    });
    if (endpoint == null) {
      setState(() => _hostMode = false);
      return;
    }
    KazumiDialog.showToast(message: '本机房间已就绪 $endpoint');
  }

  /// Tries a TCP connect to the address we just advertised. A closed port here
  /// is the usual reason the other side reports "远程计算机拒绝网络连接".
  Future<void> _probeHost() async {
    final String? endpoint = _hostEndpoint;
    if (endpoint == null) {
      return;
    }
    final SyncPlayEndPoint? parsed = parseSyncPlayEndPoint(endpoint);
    if (parsed == null) {
      return;
    }
    setState(() {
      _probingHost = true;
      _probeResult = null;
    });
    Socket? socket;
    try {
      socket = await Socket.connect(
        parsed.host,
        parsed.port,
        timeout: const Duration(seconds: 2),
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _probeResult = '端口可达 ✓ $endpoint';
        _probingHost = false;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _probeResult = '连不上 $endpoint，先放行防火墙/关闭代理再试';
        _probingHost = false;
      });
      KazumiLogger().w('SyncPlay: host port probe failed', error: error);
    } finally {
      socket?.destroy();
    }
  }

  Future<void> _copyInvite() async {
    final String room = _roomController.text.trim();
    final String endpoint = _hostMode ? (_hostEndpoint ?? '') : _endpoint;
    if (room.isEmpty || endpoint.isEmpty) {
      return;
    }
    await _copy('kazoomi 一起看｜房间号 $room｜同步服务器 $endpoint');
  }

  String? _validateRoom(String value) {
    if (value.isEmpty) {
      return '请输入房间号';
    }
    if (!RegExp(r'^[0-9]{6,10}$').hasMatch(value)) {
      return '房间号为 6-10 位数字';
    }
    return null;
  }

  String? _validateNickname(String value) {
    if (value.isEmpty) {
      return '请输入昵称';
    }
    if (!RegExp(r'^[a-zA-Z]{4,12}$').hasMatch(value)) {
      return '昵称为 4-12 位英文字母';
    }
    return null;
  }

  Future<void> _joinRoom({required bool create}) async {
    final String username = _nicknameController.text.trim();
    final String room = _roomController.text.trim();
    final String? nicknameError = _validateNickname(username);
    if (nicknameError != null) {
      KazumiDialog.showToast(message: '一起看：$nicknameError');
      return;
    }
    final String? roomError = _validateRoom(room);
    if (roomError != null) {
      KazumiDialog.showToast(message: '一起看：$roomError');
      return;
    }
    GStorage.putSetting<String>(SettingsKeys.syncPlayUserName, username);

    String endpoint = _endpoint;
    if (_hostMode) {
      final String? address = await _syncplay.startHostServer();
      if (address == null) {
        return;
      }
      _hostEndpoint = address;
      endpoint = '127.0.0.1:${_syncplay.hostedServerPort}';
    }
    GStorage.putSetting<String>(SettingsKeys.syncPlayEndPoint, endpoint);
    _messages.clear();
    await widget.playerController
        .createSyncPlayRoom(room, username, widget.changeEpisode);
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _leaveRoom() async {
    await widget.playerController.exitSyncPlayRoom();
    if (!mounted) {
      return;
    }
    setState(() {
      _messages.clear();
      _members = const <String>[];
      _hostEndpoint = null;
      _hostMode = false;
      _endpoint = GStorage.getSetting<String>(SettingsKeys.syncPlayEndPoint);
    });
  }

  Future<void> _sendChat() async {
    final String text = _chatController.text.trim();
    if (text.isEmpty) {
      return;
    }
    _chatController.clear();
    setState(() {
      _messages.add(_PartyMessage(
        username: _nicknameController.text.trim(),
        text: text,
        isSelf: true,
      ));
    });
    _scrollChatToBottom();
    await widget.playerController.sendSyncPlayChatMessage(text);
  }

  @override
  Widget build(BuildContext context) {
    return Observer(builder: (context) {
      final String room = _syncplay.syncplayRoom;
      final bool connecting = _syncplay.hasSession && room.isEmpty;
      final bool connected = room.isNotEmpty;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: connected
                ? _buildRoom(context, room)
                : SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                    child: connecting
                        ? _buildConnecting(context)
                        : _buildLobby(context),
                  ),
          ),
          if (connected) _buildChatComposer(context),
        ],
      );
    });
  }

  Widget _buildConnecting(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return TonalCard(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            const SizedBox.square(dimension: 22, child: LoadingIndicator()),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('正在连接', style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 2),
                  Text(
                    _serverLabel(),
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: colors.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLobby(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('和好友一起看', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          '房间内进度保持一致，聊天内容会以弹幕显示在视频上。',
          style:
              theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
        ),
        const SizedBox(height: 16),
        TonalCard(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.dns_outlined),
                title: const Text('同步服务器'),
                subtitle: Text(_serverLabel(), overflow: TextOverflow.ellipsis),
                trailing: _startingHost
                    ? const SizedBox.square(
                        dimension: 18, child: LoadingIndicator())
                    : const Icon(Icons.chevron_right_rounded),
                onTap: _startingHost ? null : _pickServer,
              ),
              if (_hostMode) ...[
                Divider(height: 1, color: colors.outlineVariant),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.lan_outlined,
                              size: 20, color: colors.primary),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _hostEndpoint ?? '正在分配地址…',
                              style: theme.textTheme.bodyMedium
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          IconButton(
                            onPressed: () => _copy(_hostEndpoint ?? ''),
                            tooltip: '复制地址',
                            icon: const Icon(Icons.copy_rounded, size: 18),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '同一局域网或同一 UU 加速器「通用联机房」的成员，把同步服务器填成上面的地址即可加入。',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: colors.onSurfaceVariant),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          TextButton.icon(
                            onPressed: _copyInvite,
                            icon: const Icon(Icons.share_rounded, size: 18),
                            label: const Text('复制邀请'),
                          ),
                          const SizedBox(width: 4),
                          TextButton.icon(
                            onPressed: _probingHost ? null : _probeHost,
                            icon: _probingHost
                                ? const SizedBox.square(
                                    dimension: 16, child: LoadingIndicator())
                                : const Icon(Icons.wifi_tethering_rounded,
                                    size: 18),
                            label: const Text('自检端口'),
                          ),
                        ],
                      ),
                      if (_probeResult != null)
                        Text(
                          _probeResult!,
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _nicknameController,
          decoration: InputDecoration(
            labelText: '昵称',
            helperText: '4-12 位英文字母',
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _roomController,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(
            labelText: '房间号',
            helperText: '6-10 位数字，双方填同一个',
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
            suffixIcon: IconButton(
              tooltip: '随机房间号',
              onPressed: () =>
                  setState(() => _roomController.text = _randomRoomNumber()),
              icon: const Icon(Icons.casino_outlined),
            ),
          ),
        ),
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: () => _joinRoom(create: true),
                icon: const Icon(Icons.add_circle_outline_rounded),
                label: const Text('创建房间'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: () => _joinRoom(create: false),
                icon: const Icon(Icons.login_rounded),
                label: const Text('加入房间'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildRoom(BuildContext context, String room) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final String endpoint =
        _hostMode ? '本机开房' : GStorage.getSetting<String>(
            SettingsKeys.syncPlayEndPoint);
    final SyncPlayEndPoint? parsed = parseSyncPlayEndPoint(
        GStorage.getSetting<String>(SettingsKeys.syncPlayEndPoint));
    final bool showRtt =
        !_hostMode && parsed != null && isOfficialSyncPlayEndPoint(parsed);

    return ListView(
      controller: _chatScrollController,
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      children: [
        TonalCard(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('当前房间',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant)),
                      const SizedBox(height: 2),
                      Text(room,
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                            letterSpacing: 2,
                          )),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '复制房间号',
                  onPressed: () => _copy(room),
                  icon: const Icon(Icons.copy_rounded, size: 18),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        TonalCard(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.dns_outlined,
                        size: 18, color: colors.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _hostMode && _hostEndpoint != null
                            ? '$_hostEndpoint（本机开房）'
                            : endpoint,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: colors.onSurfaceVariant),
                      ),
                    ),
                    if (showRtt)
                      Text(
                        '${_syncplay.syncplayClientRtt} ms',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: colors.onSurfaceVariant),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final String member in _members)
                      Chip(
                        avatar: Icon(
                          member == _nicknameController.text.trim()
                              ? Icons.person_rounded
                              : Icons.person_outline_rounded,
                          size: 16,
                        ),
                        label: Text(member),
                        visualDensity: VisualDensity.compact,
                      ),
                    if (_members.isEmpty)
                      Text('等待成员加入',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant)),
                  ],
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton.icon(
                    onPressed: _leaveRoom,
                    icon: const Icon(Icons.logout_rounded, size: 18),
                    label: const Text('退出房间'),
                    style: TextButton.styleFrom(
                      foregroundColor: colors.onErrorContainer,
                      backgroundColor: colors.errorContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        if (_messages.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              '还没有聊天，发一句试试（也会显示成弹幕）。',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: colors.onSurfaceVariant),
            ),
          )
        else
          for (final _PartyMessage message in _messages)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${message.username}：',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: message.isSelf ? colors.primary : colors.tertiary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Expanded(
                    child: Text(message.text, style: theme.textTheme.bodyMedium),
                  ),
                ],
              ),
            ),
      ],
    );
  }

  Widget _buildChatComposer(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _chatController,
              focusNode: _chatFocus,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _sendChat(),
              decoration: InputDecoration(
                isDense: true,
                hintText: '说点什么…',
                filled: true,
                fillColor: colors.surfaceContainerHigh,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          IconButton.filled(
            onPressed: _sendChat,
            tooltip: '发送',
            icon: const Icon(Icons.send_rounded, size: 18),
          ),
        ],
      ),
    );
  }
}

class _ServerPickerSheet extends StatefulWidget {
  const _ServerPickerSheet({
    required this.currentEndpoint,
    required this.publicServers,
    required this.hostModeOption,
  });

  final String currentEndpoint;
  final List<String> publicServers;
  final String hostModeOption;

  @override
  State<_ServerPickerSheet> createState() => _ServerPickerSheetState();
}

class _ServerPickerSheetState extends State<_ServerPickerSheet> {
  static const String _customOption = 'custom://';

  final TextEditingController _customController = TextEditingController();
  late String _selected;
  String? _customError;

  @override
  void initState() {
    super.initState();
    _selected = widget.currentEndpoint;
    if (!widget.publicServers.contains(_selected) &&
        _selected != widget.hostModeOption) {
      _customController.text = _selected;
      _selected = _customOption;
    }
  }

  @override
  void dispose() {
    _customController.dispose();
    super.dispose();
  }

  void _save() {
    String value = _selected;
    if (value == _customOption) {
      value = _customController.text.trim();
      if (parseSyncPlayEndPoint(value) == null) {
        setState(() => _customError = '地址格式为 host:port');
        return;
      }
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text('同步服务器', style: theme.textTheme.titleMedium),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  tooltip: '关闭',
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '公共服务器由 Syncplay 提供，成员填同一个房间号即可；没有公网时选「本机开房」，同一局域网 / UU 通用联机房也能一起看。',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: colors.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  for (final String endPoint in widget.publicServers)
                    RadioListTile<String>(
                      value: endPoint,
                      groupValue: _selected,
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(endPoint),
                      subtitle: const Text('公共服务器'),
                      onChanged: (value) =>
                          setState(() => _selected = value ?? endPoint),
                    ),
                  RadioListTile<String>(
                    value: widget.hostModeOption,
                    groupValue: _selected,
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('本机开房'),
                    subtitle: const Text('局域网 / UU 加速器「通用联机房」'),
                    onChanged: (value) => setState(
                        () => _selected = value ?? widget.hostModeOption),
                  ),
                  RadioListTile<String>(
                    value: _customOption,
                    groupValue: _selected,
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('自定义服务器'),
                    onChanged: (value) =>
                        setState(() => _selected = value ?? _customOption),
                  ),
                  if (_selected == _customOption)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: TextField(
                        controller: _customController,
                        autofocus: true,
                        decoration: InputDecoration(
                          labelText: 'host:port',
                          errorText: _customError,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
            child: Row(
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const Spacer(),
                FilledButton(onPressed: _save, child: const Text('保存')),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
