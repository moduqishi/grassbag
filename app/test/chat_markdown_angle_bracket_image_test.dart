import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/temporary_attachment_image.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _samplePngB64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAACXBIWXMAAAPoAAAD6AG1e1Jr'
    'AAAAEElEQVQImWMIat0IRwzEcQB3YhiBChxn8QAAAABJRU5ErkJggg==';

const _sampleEphemImgPath =
    '/tmp/grassbag-ephemeral/ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550/01-editorial.png';
const _sampleEphemScriptPath =
    '/tmp/grassbag-ephemeral/ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550/gen.sh';

class _RecordingWorkspaceController extends GrassBagController {
  final requestedBytePaths = <String>[];
  final requestedNormalizedPaths = <String>[];
  final String? mockWorkspaceRoot;

  _RecordingWorkspaceController({this.mockWorkspaceRoot});

  @override
  Future<Uint8List?> readWorkspaceFileBytes(String filePath) async {
    requestedBytePaths.add(filePath);
    requestedNormalizedPaths.add(
      GrassBagController.normalizeWorkspaceFileRequestPath(
        filePath,
        workspaceRoot: mockWorkspaceRoot,
      ),
    );
    return base64Decode(_samplePngB64);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    GrassBagController.disableAutoAppUpdateCheck = true;
    clearPreviewRenderCachesForTest();
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
  });

  group('CommonMark Markdown image & link destination parsing', () {
    test('unwraps angle-bracket destinations, spaces, titles, and file:// URIs', () {
      expect(
        normalizeMarkdownLinkDestinationForTest('<$_sampleEphemImgPath>'),
        _sampleEphemImgPath,
      );
      expect(
        normalizeMarkdownLinkDestinationForTest('</tmp/my folder/a.png>'),
        '/tmp/my folder/a.png',
      );
      expect(
        normalizeMarkdownLinkDestinationForTest('</tmp/my folder/a (1).png> "Editorial"'),
        '/tmp/my folder/a (1).png',
      );
      expect(
        normalizeMarkdownLinkDestinationForTest('<file:///tmp/my%20folder/a.png>'),
        'file:///tmp/my%20folder/a.png',
      );
      expect(
        decodeMarkdownFileUriForTest('file:///tmp/my%20folder/a.png'),
        '/tmp/my folder/a.png',
      );
      expect(
        decodeMarkdownFileUriForTest('file://localhost/tmp/a.png'),
        '/tmp/a.png',
      );
    });

    test('parses standalone Markdown images across angle-bracket, plain, spaced, and file:// forms', () {
      final ephemAngle = parseStandaloneMarkdownImageForTest(
        '![Editorial beauty portrait](<$_sampleEphemImgPath>)',
      );
      expect(ephemAngle, isNotNull);
      expect(ephemAngle!.alt, 'Editorial beauty portrait');
      expect(ephemAngle.url, _sampleEphemImgPath);

      final plainAbs = parseStandaloneMarkdownImageForTest(
        '![Portrait]($_sampleEphemImgPath)',
      );
      expect(plainAbs, isNotNull);
      expect(plainAbs!.url, _sampleEphemImgPath);

      final spacedAngle = parseStandaloneMarkdownImageForTest(
        '![Spaced](</tmp/my folder/a.png>)',
      );
      expect(spacedAngle, isNotNull);
      expect(spacedAngle!.url, '/tmp/my folder/a.png');

      final fileUri = parseStandaloneMarkdownImageForTest(
        '![File URI](file://$_sampleEphemImgPath)',
      );
      expect(fileUri, isNotNull);
      expect(fileUri!.url, _sampleEphemImgPath);

      final angleFileUriSpaced = parseStandaloneMarkdownImageForTest(
        '![File URI Spaced](<file:///tmp/my%20folder/a.png> "Caption")',
      );
      expect(angleFileUriSpaced, isNotNull);
      expect(angleFileUriSpaced!.url, '/tmp/my folder/a.png');

      // Non-image files must NOT be parsed as standalone images
      expect(
        parseStandaloneMarkdownImageForTest('![Script](<$_sampleEphemScriptPath>)'),
        isNull,
      );
    });
  });

  group('Workspace path normalization (/tmp <-> /private/tmp)', () {
    test('strips matching workspace root across /tmp and /private/tmp aliases', () {
      const privateRoot =
          '/private/tmp/grassbag-ephemeral/ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550';
      const tmpRoot =
          '/tmp/grassbag-ephemeral/ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550';

      expect(
        GrassBagController.normalizeWorkspaceFileRequestPath(
          _sampleEphemImgPath,
          workspaceRoot: privateRoot,
        ),
        '01-editorial.png',
      );
      expect(
        GrassBagController.normalizeWorkspaceFileRequestPath(
          '/private/tmp/grassbag-ephemeral/ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550/01-editorial.png',
          workspaceRoot: tmpRoot,
        ),
        '01-editorial.png',
      );
      expect(
        GrassBagController.normalizeWorkspaceFileRequestPath(
          '<file:///tmp/grassbag-ephemeral/ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550/sub%20dir/a.png>',
          workspaceRoot: privateRoot,
        ),
        'sub dir/a.png',
      );
    });

    test('preserves out-of-workspace absolute paths intact for backend 403 enforcement', () {
      const privateRoot =
          '/private/tmp/grassbag-ephemeral/ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550';

      expect(
        GrassBagController.normalizeWorkspaceFileRequestPath(
          '/etc/passwd',
          workspaceRoot: privateRoot,
        ),
        '/etc/passwd',
      );
      expect(
        GrassBagController.normalizeWorkspaceFileRequestPath(
          '/tmp/grassbag-ephemeral/ephem-other/secret.png',
          workspaceRoot: privateRoot,
        ),
        '/tmp/grassbag-ephemeral/ephem-other/secret.png',
      );
    });
  });

  group('TurnView widget rendering for angle-bracket local images and links', () {
    Future<_RecordingWorkspaceController> mountTurn(
      WidgetTester tester,
      String assistantMarkdown, {
      required bool isTemporary,
      String? workspaceRoot,
    }) async {
      final ctrl = _RecordingWorkspaceController(mockWorkspaceRoot: workspaceRoot);
      final pc = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(pc.dispose);
      pc.read(appProvider);
      if (isTemporary) {
        ctrl.startTemporaryChat(announce: false);
      }
      final turn = NormalizedTurn(
        turnId: 'turn-angle-bracket-test',
        status: 'completed',
        userMessage: const NormalizedUserMessage(id: 'u1', text: 'render image'),
        assistantText: assistantMarkdown,
      );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: pc,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
                .toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: TurnView(turn: turn, onOpenTerminal: () {}),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return ctrl;
    }

    testWidgets('renders real-world ephemeral angle-bracket image & gen.sh link in temporary chat', (tester) async {
      const sampleMarkdown =
          '![Editorial beauty portrait](<$_sampleEphemImgPath>)\n'
          '[gen.sh](<$_sampleEphemScriptPath>)';

      final ctrl = await mountTurn(
        tester,
        sampleMarkdown,
        isTemporary: true,
        workspaceRoot:
            '/private/tmp/grassbag-ephemeral/ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550',
      );

      expect(ctrl.requestedBytePaths, [_sampleEphemImgPath]);
      expect(ctrl.requestedNormalizedPaths, ['01-editorial.png']);
      expect(find.byType(TemporaryAttachmentRaster), findsOneWidget);
      expect(find.textContaining('![Editorial beauty portrait]'), findsNothing);
      expect(find.textContaining('gen.sh', findRichText: true), findsOneWidget);
      expect(find.textContaining('</tmp/', findRichText: true), findsNothing);
    });

    testWidgets('renders angle-bracket spaced path and file:// image in ordinary chat', (tester) async {
      const sampleMarkdown =
          '![Spaced](</tmp/my folder/a.png>)\n\n'
          '![FileUri](file://$_sampleEphemImgPath)';

      final ctrl = await mountTurn(
        tester,
        sampleMarkdown,
        isTemporary: false,
      );

      expect(ctrl.requestedBytePaths, [
        '/tmp/my folder/a.png',
        _sampleEphemImgPath,
      ]);
      expect(find.byType(Image), findsNWidgets(2));
      expect(find.textContaining('![Spaced]'), findsNothing);
      expect(find.textContaining('![FileUri]'), findsNothing);
    });
  });
}
