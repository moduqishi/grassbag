import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../state/draft_save_status.dart';
import '../../theme/grassbag_theme.dart';

/// Only appears after the platform rejects an ordinary draft. This occupies
/// one row of the existing composer, not a toast, overlay or new glass layer.
class ComposerDraftWarning extends StatelessWidget {
  const ComposerDraftWarning({
    super.key,
    required this.status,
    required this.scope,
    required this.isClear,
    required this.onRetry,
  });

  final DraftSaveStatus status;
  final DraftScope scope;
  final bool Function() isClear;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: status,
      builder: (context, _) {
        if (!status.failed(scope)) return const SizedBox.shrink();
        final tokens = GrassBagTokens.of(context);
        final retrying = status.retrying(scope);
        final clearing = isClear();
        final message = clearing ? '未能清除旧草稿' : '草稿尚未保存';
        final detail = clearing ? '重开应用可能看到旧内容' : '退出应用可能丢失';
        return TextFieldTapRegion(
          child: Row(
            key: const ValueKey('ordinary-draft-save-warning'),
            children: [
              const SizedBox(width: 6),
              Icon(CupertinoIcons.exclamationmark_circle,
                  size: 16, color: tokens.warn),
              const SizedBox(width: 7),
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: LayoutBuilder(
                    builder: (context, limits) => Text(
                      limits.maxWidth >
                              MediaQuery.textScalerOf(context).scale(13) * 18
                          ? '$message，$detail'
                          : message,
                      semanticsLabel: '$message，$detail',
                      style: TextStyle(
                          color: tokens.text, fontSize: 13, height: 1.35),
                    ),
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey('ordinary-draft-save-retry'),
                onPressed: retrying ? null : onRetry,
                style: TextButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  foregroundColor: tokens.primary,
                  disabledForegroundColor: tokens.text2,
                  textStyle: Theme.of(context)
                      .textTheme
                      .labelLarge
                      ?.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                child: Text(
                  retrying ? '保存中' : '重试',
                  semanticsLabel: retrying ? '正在保存草稿' : '重试保存草稿，不发送消息',
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
