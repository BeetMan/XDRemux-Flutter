import 'dart:ffi';
import 'dart:io';

import 'package:xdremux/ffi/transfer_ffi.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';

/// Load the libraries from the unpacked MSIX, independently of the build tree.
void main(List<String> args) {
  final bundle = Directory(args.first).absolute.path;
  final source = File('integration_test/assets/motion1.jpg').absolute;
  DynamicLibrary.open('$bundle/xdremux_core.dll');
  TransferBindings('$bundle/xdremux_transfer.dll');
  final version = XdRemuxFFI.version();
  if (version != args[1]) throw StateError('Unexpected Rust version: $version');
  final dir = Directory.systemTemp.createTempSync('store-smoke-');
  try {
    final path = '${dir.path}/motion1_iso.heic';
    final result = XdRemuxFFI.convert(source.path, path, oppoCompat: 2);
    try {
      if (!result.success) {
        throw StateError(
          result.errorMessage.toDartStringOrNull() ?? 'Conversion failed',
        );
      }
    } finally {
      XdRemuxFFI.freeResult(result);
    }
    if (!XdRemuxFFI.verifyOutput(path)) throw StateError('Invalid HDR output');
    stdout.writeln('MSIX core $version, transfer ABI and HDR HEIC verified.');
  } finally {
    dir.deleteSync(recursive: true);
  }
}
