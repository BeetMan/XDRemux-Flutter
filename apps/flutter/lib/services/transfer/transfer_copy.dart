import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'transfer_live_photo.dart';
import 'transfer_models.dart';

final _receiptId = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

Future<void> _directory(Directory dir) async {
  final type = await FileSystemEntity.type(dir.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    await dir.create();
  } else if (type != FileSystemEntityType.directory) {
    throw const TransferException('unsafe_storage');
  }
}

Future<String> _hash(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

Future<Map<String, dynamic>> readTransferMarker(File marker) async {
  if (await FileSystemEntity.type(marker.path, followLinks: false) !=
          FileSystemEntityType.file ||
      await marker.length() > 16384) {
    throw const TransferException('unsafe_storage');
  }
  try {
    return jsonDecode(await marker.readAsString()) as Map<String, dynamic>;
  } catch (_) {
    throw const TransferException('unsafe_storage');
  }
}

Future<void> _recoverStaging(Directory inputs) async {
  await for (final entry in inputs.list(followLinks: false)) {
    final name = entry.path.split(RegExp(r'[/\\]')).last;
    if (!RegExp(r'^transfer-staging-[A-Za-z0-9_-]+$').hasMatch(name)) continue;
    if (entry is! Directory) throw const TransferException('unsafe_storage');
    final children = await entry.list(followLinks: false).toList();
    if (children.length > 3 ||
        children.any(
          (c) =>
              c is! File ||
              !(c.path.split(RegExp(r'[/\\]')).last == 'receipt.json' ||
                  transferImageName(c.path) ||
                  c.path.toLowerCase().endsWith('.mov')),
        )) {
      throw const TransferException('unsafe_storage');
    }
    for (final child in children) {
      await child.delete();
    }
    await entry.delete();
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? digest;
  @override
  void add(Digest value) {
    digest = value;
  }

  @override
  void close() {}
}

/// Runs in the worker. Caller holds the native read lease throughout this call.
Future<Map<String, dynamic>> copyTransferInput(
  String supportRoot,
  Map<String, dynamic> lease, {
  Future<void> Function(int bytes)? checkSpace,
}) async {
  final receipt = Map<String, dynamic>.from(lease['receipt'] as Map);
  final id = receipt['id'] as String;
  final name = receipt['name'] as String;
  final size = receipt['size'] as int;
  final hash = receipt['sha256'] as String;
  if (!_receiptId.hasMatch(id) ||
      !transferSafeName(name) ||
      size < 0 ||
      !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hash)) {
    throw const TransferException('unsafe_storage');
  }
  final live = isLivePhotoZip(name);
  if (!live && !transferImageName(name)) {
    throw const TransferException('unsupported');
  }
  final support = Directory(supportRoot);
  await _directory(support);
  final inputs = Directory(
    '$supportRoot${Platform.pathSeparator}xdremux_checkpoint_inputs',
  );
  await _directory(inputs);
  await _recoverStaging(inputs);
  final bucket = Directory(
    '${inputs.path}${Platform.pathSeparator}transfer-$id',
  );
  final destination = File('${bucket.path}${Platform.pathSeparator}$name');
  final output =
      '$supportRoot${Platform.pathSeparator}xdremux_transfer_outputs${Platform.pathSeparator}$id';
  final source = File(lease['path'] as String);
  if (await FileSystemEntity.type(source.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const TransferException('unsafe_storage');
  }
  if (await source.length() != size) {
    throw const TransferException('checksum_mismatch');
  }
  if (live) {
    return _prepareLivePhoto(
      source: source,
      inputs: inputs,
      bucket: bucket,
      receipt: {'id': id, 'name': name, 'size': size, 'sha256': hash},
      output: output,
      checkSpace: checkSpace,
    );
  }
  final outputDir = Directory(output);
  await _directory(outputDir.parent);
  await _directory(outputDir);
  // Cheap content gate; final admission still belongs to the existing classifier.
  final reader = await source.open();
  late List<int> header;
  try {
    header = await reader.read(64);
  } finally {
    await reader.close();
  }
  final jpeg =
      header.length >= 3 &&
      header[0] == 255 &&
      header[1] == 216 &&
      header[2] == 255;
  final heif =
      header.length >= 12 &&
      ascii.decode(header.sublist(4, 8), allowInvalid: true) == 'ftyp' &&
      [
        'heic',
        'heix',
        'hevc',
        'hevx',
        'mif1',
        'msf1',
      ].contains(ascii.decode(header.sublist(8, 12), allowInvalid: true));
  if (!(name.toLowerCase().endsWith('.jpg') ||
          name.toLowerCase().endsWith('.jpeg')
      ? jpeg
      : heif)) {
    throw const TransferException('unsupported');
  }
  if (await FileSystemEntity.type(bucket.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    await _directory(bucket);
    final recorded = await readTransferMarker(
      File('${bucket.path}${Platform.pathSeparator}receipt.json'),
    );
    if (recorded['id'] != id ||
        recorded['name'] != name ||
        recorded['size'] != size ||
        recorded['sha256'].toString().toLowerCase() != hash.toLowerCase()) {
      throw const TransferException('unsafe_storage');
    }
    if (await FileSystemEntity.type(destination.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await destination.length() != size ||
        await _hash(destination) != hash.toLowerCase()) {
      throw const TransferException('unsafe_storage');
    }
  } else {
    await checkSpace?.call(size);
    final staging = await inputs.createTemp('transfer-staging-');
    try {
      final target = File('${staging.path}${Platform.pathSeparator}$name');
      final sink = _DigestSink();
      final digest = sha256.startChunkedConversion(sink);
      final file = await target.open(mode: FileMode.writeOnly);
      var written = 0;
      try {
        await for (final chunk in source.openRead()) {
          written += chunk.length;
          if (written > size) {
            throw const TransferException('checksum_mismatch');
          }
          digest.add(chunk);
          await file.writeFrom(chunk);
        }
        digest.close();
        if (written != size || sink.digest.toString() != hash.toLowerCase()) {
          throw const TransferException('checksum_mismatch');
        }
        await file.flush();
      } finally {
        await file.close();
      }
      await File(
        '${staging.path}${Platform.pathSeparator}receipt.json',
      ).writeAsString(
        jsonEncode({
          'id': id,
          'name': name,
          'size': size,
          'sha256': hash,
          'state': 'prepared',
        }),
        flush: true,
      );
      await staging.rename(bucket.path);
    } finally {
      if (await staging.exists()) {
        // Only files created by this attempt; never recursively traverse a link.
        for (final child in await staging.list(followLinks: false).toList()) {
          if (child is File) await child.delete();
        }
        await staging.delete();
      }
    }
  }
  return {
    'receiptId': id,
    'path': destination.path,
    'outputDirectory': output,
    'name': name,
  };
}

/// The marker describes the data actually stored in each receipt bucket.
List<({String name, int size})> transferCopyMembers(Map data) {
  final name = data['name'];
  final size = data['size'];
  if (name is! String || !transferSafeName(name) || size is! int || size < 0) {
    throw const TransferException('unsafe_storage');
  }
  if (transferImageName(name)) return [(name: name, size: size)];
  if (!isLivePhotoZip(name)) throw const TransferException('unsafe_storage');

  final members = <({String name, int size})>[];
  for (final field in ['still', 'movie']) {
    final member = data[field];
    if (member is! Map) throw const TransferException('unsafe_storage');
    final memberName = member['name'];
    final memberSize = member['size'];
    if (memberName is! String ||
        !transferSafeName(memberName) ||
        memberSize is! int ||
        memberSize <= 0 ||
        !(field == 'still'
            ? transferImageName(memberName)
            : memberName.toLowerCase().endsWith('.mov'))) {
      throw const TransferException('unsafe_storage');
    }
    members.add((name: memberName, size: memberSize));
  }
  return members;
}

Future<Map<String, dynamic>> _prepareLivePhoto({
  required File source,
  required Directory inputs,
  required Directory bucket,
  required Map<String, dynamic> receipt,
  required String output,
  required Future<void> Function(int bytes)? checkSpace,
}) async {
  final sep = Platform.pathSeparator;
  final name = receipt['name'] as String;
  final marker = File('${bucket.path}${sep}receipt.json');
  final existing = await FileSystemEntity.type(bucket.path, followLinks: false);
  List<({String name, int size})>? recorded;
  final repair = <String>{};
  if (existing != FileSystemEntityType.notFound) {
    await _directory(bucket);
    final data = await readTransferMarker(marker);
    if (receipt.keys.any((key) => data[key] != receipt[key])) {
      throw const TransferException('unsafe_storage');
    }
    recorded = transferCopyMembers(data);
    for (final member in recorded) {
      final file = File('${bucket.path}$sep${member.name}');
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file &&
          type != FileSystemEntityType.notFound) {
        throw const TransferException('unsafe_storage');
      }
      if (type == FileSystemEntityType.notFound ||
          await file.length() != member.size) {
        repair.add(member.name);
      }
    }
  }

  if (recorded == null || repair.isNotEmpty) {
    if (await _hash(source) != (receipt['sha256'] as String).toLowerCase()) {
      throw const TransferException('checksum_mismatch');
    }
    await checkSpace?.call(await livePhotoQueueBytes(source.path, name));
    final staging = await inputs.createTemp('transfer-staging-');
    try {
      final parts = await extractLivePhotoQueueInputs(
        source.path,
        staging.path,
        name,
      );
      final still = File(parts.still), movie = File(parts.movie);
      final data = {
        ...receipt,
        'still': {
          'name': still.uri.pathSegments.last,
          'size': await still.length(),
        },
        'movie': {
          'name': movie.uri.pathSegments.last,
          'size': await movie.length(),
        },
        'state': 'prepared',
      };
      final members = transferCopyMembers(data);
      if (recorded == null) {
        await File(
          '${staging.path}${sep}receipt.json',
        ).writeAsString(jsonEncode(data), flush: true);
        await staging.rename(bucket.path);
      } else {
        if (members[0] != recorded[0] || members[1] != recorded[1]) {
          throw const TransferException('unsafe_storage');
        }
        for (final member in members.where((m) => repair.contains(m.name))) {
          await File(
            '${staging.path}$sep${member.name}',
          ).rename('${bucket.path}$sep${member.name}');
        }
      }
      recorded = members;
    } finally {
      if (await staging.exists()) {
        for (final child in await staging.list(followLinks: false).toList()) {
          await child.delete();
        }
        await staging.delete();
      }
    }
  }

  return {
    'receiptId': receipt['id'],
    'path': '${bucket.path}$sep${recorded[0].name}',
    'moviePath': '${bucket.path}$sep${recorded[1].name}',
    'outputDirectory': output,
    'name': name,
  };
}

Future<void> persistTransferAck(String inputPath, TransferIntakeAck ack) async {
  final bucket = File(inputPath).parent;
  await _directory(bucket);
  final marker = File('${bucket.path}${Platform.pathSeparator}receipt.json');
  if (await FileSystemEntity.type(marker.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const TransferException('unsafe_storage');
  }
  final data = await readTransferMarker(marker);
  data['state'] = ack.status.name;
  data['queueId'] = ack.queueId;
  final temp = File('${marker.path}.tmp');
  if (await FileSystemEntity.type(temp.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    if (await FileSystemEntity.type(temp.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const TransferException('unsafe_storage');
    }
    await temp.delete();
  }
  try {
    await temp.writeAsString(jsonEncode(data), flush: true);
    await temp.rename(marker.path);
  } finally {
    if (await temp.exists()) await temp.delete();
  }
}
