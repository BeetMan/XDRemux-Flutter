import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';
import 'transfer_models.dart';

/// LocalSend moves files, not folders, so a `.pvt` Live Photo travels as
/// `<stem>.pvt.zip` (see zipLivePhotoBundle) and is unpacked on receipt.
bool isLivePhotoZip(String name) => name.toLowerCase().endsWith('.pvt.zip');

class LivePhotoParts {
  const LivePhotoParts(this.bundle, this.still, this.movie);
  final String bundle;
  final String still;
  final String movie;
}

/// Unpacks a received archive as its original .pvt folder.
Future<LivePhotoParts> extractLivePhotoZip(
  String zipPath,
  String directory,
  String name,
) => _extract(zipPath, directory, name, queue: false);

Future<int> livePhotoQueueBytes(String zipPath, String name) => Isolate.run(() {
  final input = InputFileStream(zipPath);
  try {
    final (_, still, movie) = _readBundle(input, name, queue: true);
    return still.size + movie.size;
  } finally {
    input.closeSync();
  }
});

/// Writes just the two queue inputs directly into a private staging directory.
Future<LivePhotoParts> extractLivePhotoQueueInputs(
  String zipPath,
  String directory,
  String name,
) => _extract(zipPath, directory, name, queue: true);

String _basename(ArchiveFile entry) => entry.name.split('/').last;

(List<ArchiveFile>, ArchiveFile, ArchiveFile) _readBundle(
  InputFileStream input,
  String zipName, {
  required bool queue,
}) {
  final bundleName = zipName.substring(0, zipName.length - '.zip'.length);
  final files = <ArchiveFile>[];
  ArchiveFile? still, movie;
  try {
    final archive = ZipDecoder().decodeStream(input, throwOnError: true);
    for (final entry in archive) {
      final parts = entry.name.split('/');
      if (!entry.isFile) {
        if (parts.where((p) => p.isNotEmpty).join('/') != bundleName) {
          throw const TransferException('invalid_live_photo');
        }
        continue;
      }
      if (parts.length != 2 ||
          parts[0] != bundleName ||
          parts[1].startsWith('.') ||
          parts[1].isEmpty ||
          parts[1].contains('\\') ||
          (queue && !transferSafeName(parts[1])) ||
          entry.isSymbolicLink) {
        throw const TransferException('invalid_live_photo');
      }
      if (transferImageName(parts[1])) {
        if (still != null || entry.size <= 0) {
          throw const TransferException('invalid_live_photo');
        }
        still = entry;
      } else if (parts[1].toLowerCase().endsWith('.mov')) {
        if (movie != null || entry.size <= 0) {
          throw const TransferException('invalid_live_photo');
        }
        movie = entry;
      }
      files.add(entry);
    }
  } on ArchiveException {
    throw const TransferException('invalid_live_photo');
  }
  if (still == null || movie == null) {
    throw const TransferException('invalid_live_photo');
  }
  return (files, still, movie);
}

Future<LivePhotoParts> _extract(
  String zipPath,
  String directory,
  String name, {
  required bool queue,
}) => Isolate.run(() {
  final sep = Platform.pathSeparator;
  final bundle = queue
      ? directory
      : '$directory$sep${name.substring(0, name.length - 4)}';
  if (!queue &&
      FileSystemEntity.typeSync(bundle) != FileSystemEntityType.notFound) {
    throw const TransferException('already_exists');
  }
  final input = InputFileStream(zipPath);
  try {
    final (files, still, movie) = _readBundle(input, name, queue: queue);
    if (!queue) Directory(bundle).createSync();
    try {
      for (final entry in queue ? [still, movie] : files) {
        final path = '$bundle$sep${_basename(entry)}';
        final out = OutputFileStream(path);
        try {
          entry.writeContent(out);
        } finally {
          out.closeSync();
        }
        if (File(path).lengthSync() != entry.size) {
          throw const TransferException('invalid_live_photo');
        }
      }
    } catch (_) {
      if (!queue) Directory(bundle).deleteSync(recursive: true);
      rethrow;
    }
    return LivePhotoParts(
      bundle,
      '$bundle$sep${_basename(still)}',
      '$bundle$sep${_basename(movie)}',
    );
  } on ArchiveException {
    throw const TransferException('invalid_live_photo');
  } finally {
    input.closeSync();
  }
});

/// Writes only the still of a received `.pvt.zip` into [directory], for a
/// preview, and returns its path.
Future<String> extractLivePhotoStill(String zipPath, String directory) =>
    Isolate.run(() {
      final input = InputFileStream(zipPath);
      try {
        final stills = [
          for (final entry in ZipDecoder().decodeStream(input))
            if (entry.isFile &&
                RegExp(
                  r'^[^/]+\.pvt/[^/.][^/]*\.(heic|heif|jpe?g)$',
                  caseSensitive: false,
                ).hasMatch(entry.name))
              entry,
        ];
        if (stills.length != 1) {
          throw const TransferException('invalid_live_photo');
        }
        final path =
            '$directory${Platform.pathSeparator}${stills.single.name.split('/').last}';
        final out = OutputFileStream(path);
        stills.single.writeContent(out);
        out.closeSync();
        return path;
      } finally {
        input.closeSync();
      }
    });
