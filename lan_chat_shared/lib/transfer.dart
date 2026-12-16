/// File and folder transfer, HFS style: the bytes go over their own plain HTTP
/// requests (streamed disk to disk, resumable), so the chat WebSocket only ever
/// carries small control frames and can't be clogged by a big file.
///
/// Only the phone runs a server:
///   PC downloads:    GET /dl/{offerId}/{index}   with `Range: bytes={offset}-`
///   phone downloads: sends {"type":"get",...} on the socket, the PC answers
///                    with POST /ul/{offerId}/{index}
/// The receiver owns retrying: it knows how much it has and asks for the rest.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Ask for file [index] of an offer, starting at byte [offset].
typedef Fetch = Future<Stream<List<int>>> Function(int index, int offset);

/// Reports how many bytes of file [index] have gone out so far.
typedef OnSent = void Function(int index, int bytes);

const _stallTimeout = Duration(seconds: 20);
const _parallel = 4; // files in flight at once; matters for folders of small files

/// A file or a folder that one side has announced to the other.
class Offer {
  Offer(this.id, this.name, this.isDir, this.paths, this.sizes, [this.sources = const []]);

  final int id;
  final String name;
  final bool isDir;
  final List<String> paths; // '/'-separated, relative to the folder; [name] for a single file
  final List<int> sizes;
  final List<String> sources; // where the bytes are on disk; only known to the offering side

  int get size => sizes.fold(0, (a, b) => a + b);

  // Time based so ids from before an app restart are never reused.
  static int _newId() => DateTime.now().microsecondsSinceEpoch;

  static Future<Offer> file(String path, String name) async =>
      Offer(_newId(), name, false, [name], [await File(path).length()], [path]);

  // ponytail: empty sub-folders aren't carried over, only files.
  static Future<Offer> folder(String path) async {
    final root = Directory(path).absolute.path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final paths = <String>[], sources = <String>[];
    final sizes = <int>[];
    await for (final entity in Directory(root).list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      sources.add(entity.path);
      paths.add(entity.path.replaceAll('\\', '/').substring(root.length + 1));
      sizes.add(await entity.length());
    }
    return Offer(_newId(), root.split('/').last, true, paths, sizes, sources);
  }

  Map<String, dynamic> toJson() => {
        'type': 'offer',
        'id': id,
        'name': name,
        'dir': isDir,
        'files': [for (var i = 0; i < paths.length; i++) [paths[i], sizes[i]]],
      };

  factory Offer.fromJson(Map<dynamic, dynamic> json) {
    final files = (json['files'] as List).cast<List<dynamic>>();
    return Offer(
      json['id'] as int,
      json['name'] as String,
      json['dir'] as bool,
      [for (final f in files) f[0] as String],
      [for (final f in files) f[1] as int],
    );
  }

  Stream<List<int>> read(int index, int offset, OnSent? onSent) {
    var sent = offset;
    return File(sources[index]).openRead(offset, sizes[index]).map((chunk) {
      sent += chunk.length;
      onSent?.call(index, sent);
      return chunk;
    });
  }
}

/// Turns a name chosen by the other side into a single safe path segment, so a
/// peer can't write outside the save folder.
String safeName(String name) {
  final cleaned = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_').replaceAll(RegExp(r'[. ]+$'), '');
  return cleaned.isEmpty ? '_' : cleaned;
}

/// Picks a path in [saveDir] that doesn't overwrite anything: "a (1).txt" etc.
Future<String> freeTarget(String saveDir, String name) async {
  await Directory(saveDir).create(recursive: true);
  final clean = safeName(name);
  final dot = clean.lastIndexOf('.');
  final stem = dot > 0 ? clean.substring(0, dot) : clean;
  final ext = dot > 0 ? clean.substring(dot) : '';
  for (var n = 0;; n++) {
    final path = '$saveDir/${n == 0 ? clean : '$stem ($n)$ext'}';
    if (await FileSystemEntity.type(path) == FileSystemEntityType.notFound &&
        await FileSystemEntity.type('$path.part') == FileSystemEntityType.notFound) {
      return path;
    }
  }
}

/// Downloads [offer] to [target]. Data lands in "$target.part" and is renamed
/// when complete; calling again with the same target resumes where it stopped.
Future<void> receive(
  Offer offer,
  String target,
  Fetch fetch, {
  void Function(double fraction)? onProgress,
  int retries = 30,
  Duration retryDelay = const Duration(seconds: 2),
}) async {
  final part = '$target.part';
  if (offer.isDir) await Directory(part).create(recursive: true);
  final got = List<int>.filled(offer.sizes.length, 0);
  final total = offer.size;
  var done = 0, lastPercent = -1;
  void report(int index, int bytes) {
    done += bytes - got[index];
    got[index] = bytes;
    final percent = total == 0 ? 100 : done * 100 ~/ total;
    if (percent != lastPercent) {
      lastPercent = percent;
      onProgress?.call(total == 0 ? 1 : done / total);
    }
  }

  var next = 0;
  var failed = false;
  Future<void> worker() async {
    while (!failed && next < offer.sizes.length) {
      final index = next++;
      final path = offer.isDir ? '$part/${offer.paths[index].split('/').map(safeName).join('/')}' : part;
      final file = File(path);
      await file.parent.create(recursive: true);
      if (!await file.exists()) await file.create();
      final size = offer.sizes[index];
      var failures = 0;
      while (true) {
        var have = await file.length();
        if (have > size) {
          await file.writeAsBytes(const []);
          have = 0;
        }
        report(index, have);
        if (have == size) break;
        try {
          final stream = await fetch(index, have);
          final sink = file.openWrite(mode: FileMode.append);
          try {
            var count = have;
            await sink.addStream(stream.timeout(_stallTimeout).map((chunk) {
              count += chunk.length;
              report(index, count);
              return chunk;
            }));
          } finally {
            await sink.close();
          }
          if (await file.length() < size) throw const HttpException('Transfer cut short');
        } catch (_) {
          // Only give up after many attempts in a row that moved nothing.
          failures = await file.length() > have ? 0 : failures + 1;
          if (failures >= retries) {
            failed = true;
            rethrow;
          }
          await Future<void>.delayed(retryDelay);
        }
      }
    }
  }

  await Future.wait([for (var i = 0; i < _parallel; i++) worker()]);
  if (offer.isDir) {
    await Directory(part).rename(target);
  } else {
    await File(part).rename(target);
  }
}

// ---------------------------------------------------------------- phone side

/// The phone's HTTP routes, plus its way of pulling a file from the PC.
class TransferServer {
  TransferServer({this.onSent});

  final offers = <int, Offer>{}; // what this phone has offered
  final void Function(Offer offer, int index, int bytes)? onSent;
  final _waiting = <String, Completer<HttpRequest>>{}; // uploads we asked for

  /// [send] writes a control frame to the chat socket.
  Fetch fetchFromPeer(int offerId, void Function(String frame) send) => (index, offset) async {
        final key = '$offerId/$index';
        final completer = _waiting[key] = Completer<HttpRequest>();
        try {
          send(jsonEncode({'type': 'get', 'id': offerId, 'index': index, 'offset': offset}));
          final request = await completer.future.timeout(_stallTimeout);
          return _body(request);
        } finally {
          _waiting.remove(key);
        }
      };

  Stream<List<int>> _body(HttpRequest request) async* {
    try {
      yield* request.timeout(_stallTimeout);
    } finally {
      request.response.close().ignore();
    }
  }

  Future<void> handle(HttpRequest request) async {
    final parts = request.uri.pathSegments;
    final response = request.response;
    try {
      if (parts.length == 3 && request.method == 'POST' && parts[0] == 'ul') {
        final waiting = _waiting.remove('${parts[1]}/${parts[2]}');
        if (waiting != null) return waiting.complete(request); // answered once consumed
      } else if (parts.length == 3 && request.method == 'GET' && parts[0] == 'dl') {
        final offer = offers[int.tryParse(parts[1])];
        final index = int.tryParse(parts[2]) ?? -1;
        final range = request.headers.value(HttpHeaders.rangeHeader) ?? 'bytes=0-';
        final offset = int.tryParse(range.replaceAll(RegExp(r'^bytes=|-$'), '')) ?? 0;
        if (offer != null && index >= 0 && index < offer.sizes.length && offset >= 0 && offset < offer.sizes[index]) {
          response.statusCode = offset == 0 ? HttpStatus.ok : HttpStatus.partialContent;
          response.contentLength = offer.sizes[index] - offset;
          response.headers.contentType = ContentType.binary;
          await response.addStream(offer.read(index, offset, (i, n) => onSent?.call(offer, i, n)));
          return await response.close();
        }
      }
      response.statusCode = HttpStatus.notFound;
      await response.close();
    } catch (_) {
      // Link dropped mid-way; the receiver notices and asks for the rest.
      response.close().ignore();
    }
  }
}

// ------------------------------------------------------------------- PC side

HttpClient transferClient() => HttpClient()
  ..connectionTimeout = const Duration(seconds: 5)
  ..autoUncompress = false
  ..findProxy = (_) => 'DIRECT';

Fetch fetchFromServer(HttpClient client, String host, int port, int offerId) => (index, offset) async {
      final request = await client.get(host, port, '/dl/$offerId/$index').timeout(_stallTimeout);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      final response = await request.close().timeout(_stallTimeout);
      final expected = offset == 0 ? HttpStatus.ok : HttpStatus.partialContent;
      if (response.statusCode != expected) {
        await response.drain<void>();
        throw HttpException('Phone no longer has this file (${response.statusCode})');
      }
      return response;
    };

/// Sends the bytes the phone asked for with a "get" frame.
Future<void> upload(HttpClient client, String host, int port, Offer offer, int index, int offset, {OnSent? onSent}) async {
  final request = await client.post(host, port, '/ul/${offer.id}/$index');
  request.contentLength = offer.sizes[index] - offset;
  request.headers.contentType = ContentType.binary;
  await request.addStream(offer.read(index, offset, onSent));
  final response = await request.close();
  await response.drain<void>();
}
