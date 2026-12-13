import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/mini_app_import_plan.dart';
import '../../ui_adapter/mini_app_permissions.dart';
import 'mini_app_changes_page.dart';

/// Comparison is local and read-only. An untrusted archive cannot nominate
/// another project by ID, supply either navigation target, or inherit a grant.
class MiniAppImportComparison extends StatelessWidget {
  const MiniAppImportComparison({
    super.key,
    required this.item,
    required this.added,
    required this.openDetails,
  });
  final MiniAppImportItem item;
  final List<GbMiniAppPermission> added;
  final ValueChanged<Widget> openDetails;

  static String _version(String version) =>
      RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9.+_-]{0,39}$').hasMatch(version) ? version : '未标明';

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final next = item.source;
    final previous = item.previous;
    final secondary = TextStyle(color: t.text2, fontSize: 13, height: 1.45);
    final label = previous != null
        ? '本机 ${_version(previous.version)} · 导入 ${_version(next.version)}'
        : '导入版本 ${_version(next.version)}';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(label, style: secondary),
      if (item.renamed) ...[
        Divider(color: t.sep, height: 24),
        Text('另存为「${item.localName}」',
            style: TextStyle(color: t.text, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        Text(
            item.sameNameCount > 1
                ? '本机已有多个同名项目，无法唯一比较。原项目仍需手动改名才能使用链接。'
                : previous != null
                    ? '来源可能不同，原项目和试用链接不变。'
                    : '已避开重名或无法用于试用链接的名称。',
            style: secondary),
      ],
      if (previous != null) ...[
        if (previous.runtimeKind != next.runtimeKind) Text('项目格式不同，无法逐文件比较。', style: secondary),
        if (added.isNotEmpty)
          Text('新增权限：${added.map((p) => p.label).join('、')}',
              style: secondary.copyWith(color: t.warn)),
        if (item.canCompareFiles) ...[
          if (previous.entryFile != next.entryFile)
            Text('入口不同：${previous.entryFile} → ${next.entryFile}', style: secondary),
          if (item.differences.isEmpty)
            Text('包内文件内容相同', style: secondary)
          else
            ImportDetailButton(
                label: '查看 ${item.differences.length} 个文件差异',
                onTap: () {
                  final paths = item.differences;
                  if (paths.length == 1 && !_binary(item, paths.single)) {
                    openDetails(_file(item, paths.single));
                  } else {
                    openDetails(ImportDetailsPage(item: item, openDetails: openDetails));
                  }
                }),
        ],
      ],
    ]);
  }
}

bool _binary(MiniAppImportItem item, String path) => [
      item.previous?.files[path],
      item.source.files[path]
    ].any((s) => s != null && s.startsWith('data:') && s.contains(';base64,'));

Widget _file(MiniAppImportItem item, String path) => MiniAppChangesPage(
    path: path, before: item.previous!.files[path], after: item.source.files[path]);

class ImportDetailButton extends StatelessWidget {
  const ImportDetailButton({super.key, required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return TextButton(
        style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            alignment: Alignment.centerLeft,
            foregroundColor: t.primary,
            padding: EdgeInsets.zero),
        onPressed: onTap,
        child: Row(children: [
          Expanded(child: Text(label)),
          const SizedBox(width: 8),
          const Icon(CupertinoIcons.chevron_right, size: 15),
        ]));
  }
}

/// A large collection can contain hundreds of diagnostics or files. Do not
/// silently truncate the review, build every row, or render raw binary data.
class ImportDetailsPage extends StatelessWidget {
  const ImportDetailsPage(
      {super.key, this.item, this.issues = const [], required this.openDetails});
  final MiniAppImportItem? item;
  final List<String> issues;
  final ValueChanged<Widget> openDetails;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final entry = item;
    final files = entry?.differences;
    return Scaffold(
      backgroundColor: t.bgGrouped,
      appBar: AppBar(
          backgroundColor: t.bgGrouped,
          foregroundColor: t.text,
          scrolledUnderElevation: 0,
          title: Text(entry == null ? '检查结果' : '文件差异',
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600))),
      body: SafeArea(
          child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: ListView.separated(
                  itemCount: files?.length ?? issues.length,
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                  separatorBuilder: (_, index) => Divider(color: t.sep, height: 1),
                  itemBuilder: (context, i) {
                    if (entry == null) {
                      return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: SelectableText('${i + 1}. ${issues[i]}',
                              style: TextStyle(fontSize: 14, color: t.text, height: 1.5)));
                    }
                    final path = files![i];
                    final kind = !entry.source.files.containsKey(path)
                        ? '仅本机'
                        : !entry.previous!.files.containsKey(path)
                            ? '仅导入包'
                            : '内容不同';
                    final binary = _binary(entry, path);
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(path),
                      subtitle: Text(binary ? '$kind · 二进制文件' : kind),
                      trailing: binary
                          ? null
                          : Icon(CupertinoIcons.chevron_right, size: 15, color: t.text3),
                      onTap: binary ? null : () => openDetails(_file(entry, path)),
                    );
                  },
                ),
              ))),
    );
  }
}
