import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:lan_chat_shared/transfer.dart';

const port = 8787;

// UDP discovery: broadcast `_discoverPing` and the phone answers with
// `_discoverPong` from its real address, so we don't need the IP typed in.
const discoveryPort = 8788;
const _discoverPing = 'LAN_CHAT_DISCOVER';
const _discoverPong = 'LAN_CHAT_HERE';

// Received files and folders land here.
final _saveDir = '${Platform.environment['USERPROFILE']}\\Downloads\\LanChat'.replaceAll('\\', '/');

const _bg = Color(0xFF0E0E10);
const _accent = Color(0xFFEDEDED);
const _muted = Color(0xFF8A8A8E);

void main() => runApp(const ChatApp());

class ChatApp extends StatelessWidget {
  const ChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Chat',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: _bg,
        colorScheme: const ColorScheme.dark(surface: _bg, primary: _accent),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          foregroundColor: Colors.white,
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: Colors.white.withValues(alpha: 0.06),
          contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(24),
            borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
          ),
          hintStyle: const TextStyle(color: _muted),
        ),
      ),
      home: const ChatScreen(),
    );
  }
}

/// A frame of frosted glass: blurred, tinted, thin border. Same recipe used
/// for the app bar, bubbles and input bar so the whole UI reads as one
/// material.
class Glass extends StatelessWidget {
  const Glass({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(18)),
    this.opacity = 0.08,
    this.blur = 18,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final double opacity;
  final double blur;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: opacity),
            borderRadius: borderRadius,
            border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
          ),
          child: child,
        ),
      ),
    );
  }
}

/// Background gradient glass sits on top of.
class GlassBackground extends StatelessWidget {
  const GlassBackground({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF1E1B2E), Color(0xFF0E0E10), Color(0xFF122024)],
            ),
          ),
        ),
        Positioned(top: -80, left: -60, child: _blob(const Color(0xFF7C5CFF), 260)),
        Positioned(bottom: -100, right: -80, child: _blob(const Color(0xFF2CD9C5), 300)),
        child,
      ],
    );
  }

  Widget _blob(Color color, double size) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(shape: BoxShape.circle, color: color.withValues(alpha: 0.35)),
    );
  }
}

sealed class ChatMessage {
  final bool mine;
  final DateTime time = DateTime.now();
  ChatMessage(this.mine);
}

class TextMessage extends ChatMessage {
  final String text;
  TextMessage(this.text, super.mine);
}

class FileMessage extends ChatMessage {
  final Offer offer; // a file or a whole folder
  String? target; // where it is being saved; kept so another try resumes
  String? savedPath;
  bool requested = false;
  double? progress; // 0..1 while bytes are moving, null otherwise
  final sentBytes = <int, int>{}; // sender side: bytes sent per file of the offer
  FileMessage(this.offer, {required bool mine}) : super(mine);
}

// Chat socket frames: plain text, or JSON control frames
// {"type":"offer",...} and {"type":"get",...}. File bytes never go through the
// socket, see lan_chat_shared/lib/transfer.dart.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  WebSocket? _socket;
  bool _connected = false;
  String _status = 'Disconnected';
  final _messages = <ChatMessage>[];
  final _controller = TextEditingController();
  final _hostController = TextEditingController(); // last phone address
  final _scroll = ScrollController();
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  bool _wanted = true; // false after a manual disconnect
  bool _connecting = false;
  final _client = transferClient();
  final _offers = <int, Offer>{}; // what this PC has offered
  final _sentMessages = <int, FileMessage>{}; // our own file bubbles, keyed by offer id

  // ponytail: fixed backoff ladder; short because it's a two-device link.
  static const _reconnectDelays = [1, 2, 4, 8];

  bool get _busy => _status == 'Connecting…' || _status == 'Searching…';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _connect());
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  /// Asks the network where the phone is. Returns null if nothing answers.
  Future<String?> _findPhone() async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;
      final found = Completer<String>();
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket!.receive();
        if (datagram != null && utf8.decode(datagram.data) == _discoverPong && !found.isCompleted) {
          found.complete(datagram.address.address);
        }
      }, onError: (_) {});
      // Windows sends 255.255.255.255 out of only one adapter (often a VPN or
      // Hyper-V one), so also hit each adapter's own subnet broadcast.
      // ponytail: assumes /24 (dart:io exposes no netmask) — true for phone
      // tethering/hotspots; read real masks via FFI if a /16 LAN ever matters.
      final targets = {'255.255.255.255'};
      for (final nic in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final addr in nic.addresses) {
          final octets = addr.address.split('.');
          targets.add('${octets[0]}.${octets[1]}.${octets[2]}.255');
        }
      }
      // With USB tethering or a hotspot the phone is the gateway: ask it directly.
      final routes = await Process.run('route', ['print', '-4', '0.0.0.0']);
      final gateway = RegExp(r'^\s*0\.0\.0\.0\s+0\.0\.0\.0\s+(\d+\.\d+\.\d+\.\d+)', multiLine: true);
      targets.addAll(gateway.allMatches(routes.stdout as String).map((m) => m[1]!));
      for (final target in targets) {
        socket.send(utf8.encode(_discoverPing), InternetAddress(target), discoveryPort);
      }
      return await found.future.timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    } finally {
      socket?.close();
    }
  }

  /// Connects to [host], or to wherever the phone is now. Keeps retrying.
  Future<void> _connect({String? host}) async {
    _reconnectTimer?.cancel();
    if (_connecting || _connected || !mounted) return;
    _connecting = true;
    _wanted = true;
    setState(() => _status = 'Searching…');
    try {
      final target = host ?? await _findPhone() ?? _hostController.text;
      if (target.isEmpty) throw const SocketException('No phone found');
      if (!mounted || !_wanted) return;
      setState(() => _status = 'Connecting…');
      final socket = await WebSocket.connect('ws://$target:$port', customClient: _client);
      if (!mounted || !_wanted) {
        socket.close();
        return;
      }
      socket.pingInterval = const Duration(seconds: 10); // notice a dead link
      _hostController.text = target;
      _reconnectAttempt = 0;
      setState(() {
        _socket = socket;
        _connected = true;
        _status = target;
      });
      socket.listen(
        _handleIncoming,
        onDone: () => _handleDisconnect(socket),
        onError: (_) => _handleDisconnect(socket),
      );
    } catch (_) {
      _scheduleReconnect();
    } finally {
      _connecting = false;
    }
  }

  void _scheduleReconnect() {
    if (!mounted || !_wanted) return;
    setState(() => _status = 'Looking for phone…');
    final delay = _reconnectDelays[_reconnectAttempt.clamp(0, _reconnectDelays.length - 1)];
    _reconnectAttempt++;
    _reconnectTimer = Timer(Duration(seconds: delay), _connect);
  }

  void _disconnect() {
    _wanted = false;
    _reconnectTimer?.cancel();
    final socket = _socket;
    setState(() {
      _socket = null;
      _connected = false;
      _status = 'Disconnected';
    });
    socket?.close();
  }

  void _handleDisconnect(WebSocket socket) {
    if (!identical(socket, _socket) || !mounted) return;
    setState(() {
      _socket = null;
      _connected = false;
    });
    _scheduleReconnect();
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  void _handleIncoming(dynamic data) {
    if (data is String) {
      if (data.startsWith('{')) {
        try {
          final decoded = jsonDecode(data);
          if (decoded is Map) {
            switch (decoded['type']) {
              case 'offer':
                final offer = Offer.fromJson(decoded);
                setState(() => _messages.add(FileMessage(offer, mine: false)));
                _scrollToEnd();
                return;
              case 'get':
                _serveGet(decoded['id'] as int, decoded['index'] as int, decoded['offset'] as int);
                return;
            }
          }
        } catch (_) {
          // Not a control frame after all — fall through and show it as text.
        }
      }
      setState(() => _messages.add(TextMessage(data, false)));
      _scrollToEnd();
    }
  }

  // The phone asked for one of our files.
  Future<void> _serveGet(int id, int index, int offset) async {
    final offer = _offers[id];
    if (offer == null) return;
    try {
      await upload(_client, _hostController.text, port, offer, index, offset,
          onSent: (i, bytes) => _onSent(offer, i, bytes));
    } catch (_) {
      // The phone notices the cut and asks for the rest.
    }
  }

  void _onSent(Offer offer, int index, int bytes) {
    final message = _sentMessages[offer.id];
    if (message == null || !mounted) return;
    message.sentBytes[index] = bytes;
    final done = message.sentBytes.values.fold(0, (a, b) => a + b);
    final progress = done >= offer.size ? null : done / offer.size;
    final shown = message.progress;
    // Repaint once per percent, not once per chunk.
    if (progress == null || shown == null || (progress - shown).abs() >= 0.01) {
      setState(() => message.progress = progress);
    }
  }

  Future<void> _downloadFile(FileMessage message) async {
    if (_socket == null || message.requested) return;
    setState(() => message.requested = true);
    final offer = message.offer;
    try {
      final target = message.target ??= await freeTarget(_saveDir, offer.name);
      await receive(
        offer,
        target,
        (index, offset) => fetchFromServer(_client, _hostController.text, port, offer.id)(index, offset),
        onProgress: (fraction) {
          if (mounted) setState(() => message.progress = fraction);
        },
      );
      if (mounted) setState(() => message.savedPath = target);
    } catch (e) {
      if (mounted) _showError('Could not download ${offer.name}: $e');
    } finally {
      if (mounted) {
        setState(() {
          message.requested = false;
          message.progress = null;
        });
      }
    }
  }

  void _offer(Offer offer) {
    if (_socket == null) return _showError('${offer.name} not sent: not connected');
    _offers[offer.id] = offer;
    _socket!.add(jsonEncode(offer.toJson()));
    final message = FileMessage(offer, mine: true);
    _sentMessages[offer.id] = message;
    setState(() => _messages.add(message));
    _scrollToEnd();
  }

  Future<void> _sendFolder() async {
    final path = await FilePicker.getDirectoryPath();
    if (path == null) return;
    try {
      _offer(await Offer.folder(path));
    } catch (e) {
      _showError('Folder not sent: $e');
    }
  }

  Future<void> _sendFile() async {
    final file = await FilePicker.pickFile();
    if (file == null) return;
    try {
      _offer(await Offer.file(file.path!, file.name));
    } catch (e) {
      _showError('${file.name} not sent: $e');
    }
  }

  void _send() {
    final text = _controller.text.trim();
    if (text.isEmpty || _socket == null) return;
    try {
      _socket!.add(text);
    } catch (e) {
      _showError('Message not sent: $e');
      return;
    }
    setState(() => _messages.add(TextMessage(text, true)));
    _controller.clear();
    _scrollToEnd();
  }

  Future<void> _editHost() async {
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A1D),
        title: const Text('Phone IP address', style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: _hostController,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(hintText: '192.168.43.1'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, _hostController.text),
            child: const Text('Connect'),
          ),
        ],
      ),
    );
    if (result == null || result.isEmpty) return;
    _disconnect();
    _connect(host: result);
  }

  @override
  void dispose() {
    _reconnectTimer?.cancel();
    _socket?.close();
    _client.close(force: true);
    _controller.dispose();
    _hostController.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        flexibleSpace: const Glass(borderRadius: BorderRadius.zero, child: SizedBox.expand()),
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _connected ? const Color(0xFF3ED598) : _muted,
              ),
            ),
            const SizedBox(width: 8),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: Text(
                _status,
                key: ValueKey(_status),
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500),
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: _connected ? 'Disconnect' : 'Connect',
            icon: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: Icon(
                _connected ? Icons.wifi_tethering_off : Icons.wifi_tethering,
                key: ValueKey(_connected),
              ),
            ),
            onPressed: _busy ? null : (_connected ? _disconnect : () => _connect()),
          ),
          IconButton(
            tooltip: 'Phone IP address',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _editHost,
          ),
        ],
      ),
      body: GlassBackground(
        child: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: _messages.isEmpty
                    ? Center(
                        child: Text(
                          _connected ? 'No messages yet' : 'Open LAN Chat on your phone; it connects by itself',
                          style: TextStyle(color: _muted),
                        ),
                      )
                    : ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        itemCount: _messages.length,
                        itemBuilder: (context, i) => _FadeSlideIn(
                          child: _MessageBubble(_messages[i], onDownload: _downloadFile),
                        ),
                      ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Send folder',
                      icon: const Icon(Icons.drive_folder_upload, color: Colors.white70),
                      onPressed: _socket == null ? null : _sendFolder,
                    ),
                    AnimatedOpacity(
                      duration: const Duration(milliseconds: 200),
                      opacity: _socket == null ? 0.4 : 1,
                      child: IconButton(
                        icon: const Icon(Icons.attach_file, color: Colors.white70),
                        onPressed: _socket == null ? null : _sendFile,
                      ),
                    ),
                    Expanded(
                      child: TextField(
                        controller: _controller,
                        style: const TextStyle(color: Colors.white),
                        decoration: const InputDecoration(hintText: 'Message'),
                        onSubmitted: (_) => _send(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    AnimatedOpacity(
                      duration: const Duration(milliseconds: 200),
                      opacity: _socket == null ? 0.4 : 1,
                      child: Container(
                        decoration: const BoxDecoration(color: _accent, shape: BoxShape.circle),
                        child: IconButton(
                          icon: const Icon(Icons.arrow_upward_rounded, color: _bg),
                          onPressed: _socket == null ? null : _send,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Fades and slides its child up once when first built — used so a newly
/// appended message animates in without disturbing earlier bubbles, which
/// Flutter never rebuilds since ListView.builder only grows.
class _FadeSlideIn extends StatefulWidget {
  const _FadeSlideIn({required this.child});
  final Widget child;

  @override
  State<_FadeSlideIn> createState() => _FadeSlideInState();
}

class _FadeSlideInState extends State<_FadeSlideIn> with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  )..forward();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final curved = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    return FadeTransition(
      opacity: curved,
      child: SlideTransition(
        position: Tween(begin: const Offset(0, 0.08), end: Offset.zero).animate(curved),
        child: widget.child,
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble(this.message, {required this.onDownload});
  final ChatMessage message;
  final void Function(FileMessage) onDownload;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: message.mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.6),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Glass(
            opacity: message.mine ? 0.16 : 0.08,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  switch (message) {
                TextMessage(text: final text) => SelectableText(
                    text,
                    style: const TextStyle(color: Colors.white, fontSize: 15.5, height: 1.3),
                  ),
                FileMessage f => Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(f.offer.isDir ? Icons.folder : Icons.insert_drive_file, color: Colors.white70, size: 18),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(f.offer.name, style: const TextStyle(color: Colors.white, fontSize: 15.5)),
                            const SizedBox(height: 2),
                            Text(
                              f.savedPath != null
                                  ? '${_describe(f.offer)} · saved to ${f.savedPath}'
                                  : f.progress != null
                                      ? '${(f.progress! * 100).toStringAsFixed(0)}% of ${_describe(f.offer)}'
                                      : _describe(f.offer),
                              style: const TextStyle(color: _muted, fontSize: 12),
                            ),
                            if (f.progress != null) ...[
                              const SizedBox(height: 4),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(2),
                                child: LinearProgressIndicator(
                                  value: f.progress,
                                  minHeight: 3,
                                  backgroundColor: Colors.white12,
                                  valueColor: const AlwaysStoppedAnimation(Colors.white70),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (!f.mine && f.savedPath == null && !f.requested) ...[
                        const SizedBox(width: 4),
                        IconButton(
                          tooltip: 'Download',
                          icon: const Icon(Icons.download, color: Colors.white70, size: 20),
                          onPressed: () => onDownload(f),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                        ),
                      ],
                    ],
                  ),
                  },
                  const SizedBox(height: 4),
                  Text(_formatTime(message.time), style: const TextStyle(color: _muted, fontSize: 10)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String _formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String _describe(Offer offer) =>
    offer.isDir ? '${offer.paths.length} files, ${_formatSize(offer.size)}' : _formatSize(offer.size);

String _formatTime(DateTime t) {
  final h = t.hour.toString().padLeft(2, '0');
  final m = t.minute.toString().padLeft(2, '0');
  return '$h:$m';
}
