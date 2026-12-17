import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';

/// Choose a local project without sending a prompt, changing the draft or
/// granting write access. Apply only an explicit tap on the displayed revision.
Future<void> showChatProjectPicker(
  BuildContext context,
  WidgetRef ref,
  ChatSessionScope owner,
) async {
  final controller = ref.read(appProvider.notifier);
  final state = ref.read(appProvider);
  final current = controller.beginMiniAppHandoffPreflight();
  if (!current() || state.chatScope != owner) {
    return;
  }
  if (state.isStreaming || state.loadingSession || state.isCreatingSession) {
    controller.showToast('请等当前回合结束后再关联小程序', tone: ToastTone.info);
    return;
  }
  final registry = GbMiniAppRegistry.instance;
  final loading = registry.ensureLoaded();
  final chosen = await showGrassBagSheet<GbMiniAppPackage>(
    context,
    title: '关联小程序',
    subtitle: owner.temporary
        ? '选择后，直接在本临时对话里说明要改什么。首次修改需审阅，退出临时聊天后自动解除关联。'
        : '选择后，直接在本对话里说明要改什么。首次修改需审阅，确认保存后才会记住关联。',
    icon: CupertinoIcons.square_stack_3d_up,
    androidReadableSurface: true,
    bodyBuilder: (sheet) => Consumer(
      builder: (context, ref, _) {
        if (ref.watch(appProvider.select((state) => state.chatScope)) !=
            owner) {
          return const Text('对话已切换，请关闭后重新选择。');
        }
        return FutureBuilder<void>(
          future: loading,
          builder: (context, data) {
            if (data.hasError) return const Text('读取项目失败，请关闭后重试。');
            if (data.connectionState != ConnectionState.done) {
              return const Center(child: CupertinoActivityIndicator());
            }
            final projects = registry.customApps
                .where((p) => p.isScripting && !p.importedCopy && !p.builtIn);
            if (projects.isEmpty) {
              return const Text('暂无可关联的自建 Scripting 小程序。内置示例和外部导入副本不会出现在这里。');
            }
            return GrassBagSheetSection(
              dividerIndent: 52,
              children: [
                for (final project in projects)
                  GrassBagListTile(
                    key: ValueKey('chat-project-choice-${project.id}'),
                    leading: Icon(CupertinoIcons.square_stack_3d_up,
                        color: GrassBagTokens.of(context).primary),
                    title: Text(project.name),
                    subtitle: Text(project.id),
                    onTap: () {
                      if (ModalRoute.of(sheet)?.isCurrent == true) {
                        Navigator.of(sheet).pop(project);
                      }
                    },
                  ),
              ],
            );
          },
        );
      },
    ),
  );
  if (chosen == null || !current()) return;
  if (!controller.selectChatProject(owner, chosen)) {
    controller.showToast('对话或项目已变化，请重新选择', tone: ToastTone.warn);
  }
}
