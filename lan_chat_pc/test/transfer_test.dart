// Real loopback HTTP: both directions, a mid-file cut that must resume, and a
// hostile path from the peer.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:lan_chat_shared/transfer.dart';

void main() {
  late Directory tmp;
  late HttpServer http;
  late TransferServer server;
  late HttpClient client;
  final big = List<int>.generate(3 * 1024 * 1024, (i) => Random(i).nextInt(256));

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('lanchat');
    await File('${tmp.path}/src/sub/big.bin').create(recursive: true);
    await File('${tmp.path}/src/sub/big.bin').writeAsBytes(big);
    await File('${tmp.path}/src/empty.txt').create();
    for (var i = 0; i < 20; i++) {
      await File('${tmp.path}/src/small$i.txt').writeAsString('file $i');
    }
    server = TransferServer();
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen(server.handle);
    client = transferClient();
  });

  tearDown(() async {
    client.close(force: true);
    await http.close(force: true);
    await tmp.delete(recursive: true);
  });

  Future<void> expectCopied(String target) async {
    expect(await File('$target/sub/big.bin').readAsBytes(), big);
    expect(await File('$target/empty.txt').length(), 0);
    expect(await File('$target/small19.txt').readAsString(), 'file 19');
  }

  // Cuts the first transfer of each file after some bytes, like a dropped link.
  Fetch flaky(Fetch real, List<int> offsets) {
    final cut = <int>{};
    return (index, offset) async {
      offsets.add(offset);
      final stream = await real(index, offset);
      return cut.add(index) ? stream.take(2) : stream;
    };
  }

  test('PC downloads a folder from the phone, resuming after a cut', () async {
    final offer = await Offer.folder('${tmp.path}/src');
    server.offers[offer.id] = offer;
    final remote = Offer.fromJson(jsonDecode(jsonEncode(offer.toJson())) as Map);
    final target = await freeTarget('${tmp.path}/out', remote.name);
    final offsets = <int>[];
    var last = 0.0;
    await receive(remote, target, flaky(fetchFromServer(client, '127.0.0.1', http.port, remote.id), offsets),
        onProgress: (f) => last = f, retryDelay: Duration.zero);
    await expectCopied(target);
    expect(offsets.any((o) => o > 0), isTrue, reason: 'should have resumed mid-file');
    expect(last, 1.0);
    expect(await freeTarget('${tmp.path}/out', remote.name), endsWith('src (1)'));
  });

  test('phone pulls a folder from the PC, resuming after a cut', () async {
    final offer = await Offer.folder('${tmp.path}/src');
    final target = await freeTarget('${tmp.path}/out', offer.name);
    final pull = server.fetchFromPeer(offer.id, (frame) {
      final get = jsonDecode(frame) as Map;
      upload(client, '127.0.0.1', http.port, offer, get['index'] as int, get['offset'] as int).ignore();
    });
    final offsets = <int>[];
    await receive(offer, target, flaky(pull, offsets), retryDelay: Duration.zero);
    await expectCopied(target);
    expect(offsets.any((o) => o > 0), isTrue);
  });

  test('a peer cannot write outside the save folder', () async {
    final source = await Offer.file('${tmp.path}/src/small1.txt', 'x');
    final evil = Offer(source.id, '..', true, ['../../escaped.txt'], source.sizes);
    server.offers[evil.id] = source;
    final target = await freeTarget('${tmp.path}/out', evil.name);
    await receive(evil, target, fetchFromServer(client, '127.0.0.1', http.port, evil.id));
    expect(target, '${tmp.path}/out/_');
    expect(await File('$target/_/_/escaped.txt').exists(), isTrue);
    expect(await File('${tmp.path}/escaped.txt').exists(), isFalse);
  });
}
