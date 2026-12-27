import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/transfer/transfer_intake.dart';
import 'package:xdremux/services/transfer/transfer_models.dart';
import 'package:xdremux/services/transfer/transfer_service.dart';
import 'package:xdremux/services/transfer/transfer_storage.dart';
import 'package:xdremux/widgets/queue_photo_labels.dart';

import '../tool/transfer_worker_smoke.dart' show event;

void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized();
  final fixture = Platform.environment['XDREMUX_LIVE_PHOTO_FIXTURE'];
  final library = Platform.environment['XDREMUX_TRANSFER_TEST_DLL'];

  testWidgets(
    'a real ZIP receipt restores one independent Live Photo and exports both formats',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'skipExisting': false,
        'livePhotoBundle': true,
        'applePortrait': false,
      });
      ReceiveSharingIntent.setMockValues(
        initialMedia: const [],
        mediaStream: const Stream.empty(),
      );

      final root = await Directory.systemTemp.createTemp(
        'xdremux-transfer-live-',
      );
      final support = await Directory('${root.path}/receiver').create();
      final sender = TransferService(), receiver = TransferService();
      Directory? zipParent;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      messenger.setMockMethodCallHandler(
        pathProvider,
        (_) async => support.path,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));

      final row = find.byType(QueueOutputRow);
      QueueItem queueItem() =>
          tester.state<HomePageState>(find.byType(HomePage)).queueItems.single;
      Future<void> until(bool Function() finished) async {
        for (var i = 0; i < 160 && !finished(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
        }
        expect(finished(), isTrue);
      }

      Future<void> export() async {
        await tester.tap(find.byKey(const Key('batch-primary')));
        for (var i = 0; i < 400 && !queueItem().status.isTerminal; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
          // A redo over existing output is an overwrite request that the
          // preflight dialog must confirm before the round starts.
          final dialog = find.byKey(const Key('preflight-dialog'));
          if (tester.any(dialog)) {
            final confirm = find.descendant(
              of: dialog,
              matching: find.byKey(const Key('preflight-confirm')),
            );
            if (tester.any(confirm)) {
              await tester.tap(confirm);
              await tester.pump();
            }
          }
        }
        expect(
          queueItem().status,
          QueueItemStatus.converted,
          reason: queueItem().errorMessage,
        );
        await tester.pump();
        expect(row, findsNothing);
      }

      Future<void> choose(AppleLivePhotoMode mode) async {
        // B2 contract: drive the same production mode-change entry the
        // popup's onSelected calls; the stable item ID survives receipt
        // re-imports and queue reordering.
        final state = tester.state<HomePageState>(find.byType(HomePage));
        for (var i = 0; i < 100 && !state.canEditQueue; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
        }
        expect(
          state.setAppleLivePhotoModeForItem(queueItem().id, mode),
          isTrue,
          reason: 'mode $mode must apply to the transferred item',
        );
        for (var i = 0; i < 100 && queueItem().admissionCheckInProgress; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
        }
        await tester.pumpAndSettle();
      }

      try {
        final bundle = await Directory('${root.path}/IMG_3715.pvt').create();
        final stillName = '${bundle.path}/IMG_3715.HEIC';
        final movieName = '${bundle.path}/different-name.mov';
        await File('$fixture/IMG_3715.HEIC').copy(stillName);
        await File('$fixture/IMG_3715.mov').copy(movieName);
        await File('${bundle.path}/metadata.plist').writeAsString(
          '<plist><dict><key>PFVideoComplementMetadataVersionKey</key><string>1</string></dict></plist>',
        );
        final zip = await zipLivePhotoBundle(bundle.path);
        zipParent = File(zip).parent;
        expect(
          (await sender.start(
            supportRoot: '${root.path}/sender',
            libraryPath: library,
          )).available,
          isTrue,
        );
        expect(
          (await receiver.start(
            supportRoot: support.path,
            libraryPath: library,
          )).available,
          isTrue,
        );
        final peer = await sender.command({
          'command': 'probe',
          'address': receiver.ready!['address'],
        });
        await sender.command({
          'command': 'send',
          'peer': peer,
          'paths': [zip],
        });
        final offer = (await event(receiver, 'offer'))['offer'];
        await receiver.command({
          'command': 'decide',
          'transfer_id': offer['session_id'],
          'accept': true,
        });
        expect((await event(sender, 'sent'))['report']['error'], isNull);
        final receipts =
            await receiver.command({'command': 'receipts', 'limit': 64})
                as List;
        final id = receipts.single['id'] as String;

        await tester.pumpWidget(const XdRemuxApp());
        await tester.pumpAndSettle();
        final intake = TransferIntake(receiver);
        final added = await intake.importReceipt(id);
        expect(added.status, TransferIntakeStatus.added, reason: added.reason);
        await tester.pump();
        expect(row, findsOneWidget);
        expect(queueItem().hasAppleLivePair, isTrue);
        expect(queueItem().appleLiveMoviePath, endsWith('different-name.mov'));

        await choose(AppleLivePhotoMode.googleJpeg);
        final checkpointFile = File('${support.path}/xdremux_checkpoint.jsonl');
        await until(
          () => checkpointFile.readAsStringSync().contains(
            '"appleLivePhotoMode":"googleJpeg"',
          ),
        );
        final cp = (await CheckpointService.load())!.items.single;
        final marker = File('${File(cp.inputPath).parent.path}/receipt.json');
        // The checkpoint made it to disk while the receipt ACK was still pending.
        final ack = await marker.readAsString();
        await marker.writeAsString(
          ack
              .replaceFirst('"state":"added"', '"state":"prepared"')
              .replaceFirst(',"queueId":"${added.queueId}"', ''),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(const XdRemuxApp());
        final resume = find.text('恢复');
        await until(() => tester.any(resume));
        await tester.tap(resume);
        await tester.pumpAndSettle();
        expect(row, findsOneWidget);
        expect(queueItem().id, added.queueId);
        expect(queueItem().appleLivePhotoMode, AppleLivePhotoMode.googleJpeg);

        await File(cp.appleLiveMoviePath!).delete();
        final duplicate = await intake.importReceipt(id);
        expect(duplicate.status, TransferIntakeStatus.duplicate);
        expect(duplicate.queueId, added.queueId);
        expect((await CheckpointService.load())!.items, hasLength(1));
        expect(
          File(cp.appleLiveMoviePath!).lengthSync(),
          File(movieName).lengthSync(),
        );
        await receiver.command({'command': 'delete_receipt', 'receipt_id': id});
        await receiver.dispose();

        await choose(AppleLivePhotoMode.appleLivePhoto);
        await export();
        final apple = queueItem().outputPath;
        expect(
          XdRemuxFFI.livePhotoBundleValid(livePhotoBundleDir(apple)!),
          isTrue,
        );
        await choose(AppleLivePhotoMode.googleJpeg);
        expect(queueItem().status, QueueItemStatus.pending);
        expect(queueItem().redoPending, isTrue);
        await export();
        expect(
          XdRemuxFFI.verifyGoogleMotionPhotoOutput(
            queueItem().outputPath,
            'google-jpeg',
          ),
          isTrue,
        );
        expect(
          queueItem().outputPath,
          contains('xdremux_transfer_outputs/$id/'),
        );

        final copies = await scanTransferCopies(support.path, {
          cp.appleLiveMoviePath!,
        });
        expect(copies.single.reason, 'queue');
        expect(
          copies.single.bytes,
          File(stillName).lengthSync() + File(movieName).lengthSync(),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await sender.dispose();
        await receiver.dispose();
        await zipParent?.delete(recursive: true);
        await root.delete(recursive: true);
      }
    },
    skip: fixture == null || library == null,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
