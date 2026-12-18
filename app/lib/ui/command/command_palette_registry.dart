import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable;

import '../../kernel/kernel_models.dart';

/// Highlight span `[start, end)` within a matched string (UTF-16 code unit indices).
typedef CommandHighlightSpan = ({int start, int end});

/// Logical sections rendered inside the Command Palette.
enum CommandPaletteSection {
  quickActions('快捷操作'),
  recentSessions('近期会话'),
  workspaceFiles('工作区文件'),
  featureCenters('功能中心');

  const CommandPaletteSection(this.label);

  final String label;
}

/// Filter pills displayed beneath the Command Palette search input.
enum CommandPaletteFilterTab {
  all('全部'),
  actions('操作'),
  sessions('会话'),
  files('文件');

  const CommandPaletteFilterTab(this.label);

  final String label;

  bool includesSection(CommandPaletteSection section) {
    return switch (this) {
      CommandPaletteFilterTab.all => true,
      CommandPaletteFilterTab.actions =>
        section == CommandPaletteSection.quickActions ||
            section == CommandPaletteSection.featureCenters,
      CommandPaletteFilterTab.sessions =>
        section == CommandPaletteSection.recentSessions,
      CommandPaletteFilterTab.files =>
        section == CommandPaletteSection.workspaceFiles,
    };
  }
}

/// Semantic icon tokens resolved by the UI layer without coupling registry logic to Flutter widgets.
enum CommandPaletteIcon {
  newChat,
  temporaryChat,
  terminal,
  workspaceSearch,
  exportMarkdown,
  themeDark,
  themeLight,
  settings,
  session,
  sessionRunning,
  sessionPending,
  sessionPinned,
  fileCode,
  fileDocument,
  fileGeneric,
  backgroundJobs,
  scheduledTasks,
  subagents,
  plugins,
  presets,
}

/// Capability requirement flags used to prune unavailable commands dynamically.
enum CommandCapabilityFlag {
  workspaceSearch,
  terminal,
  exportMarkdown,
  backgroundJobs,
  scheduledTasks,
  subagents,
  plugins,
  presets,
}

/// Kernel-agnostic capability & runtime state matrix driving Command Palette filtering.
@immutable
class CommandPaletteCapabilities {
  const CommandPaletteCapabilities({
    this.supportsWorkspaceSearch = true,
    this.supportsTerminal = true,
    this.supportsExportMarkdown = true,
    this.supportsBackgroundJobs = true,
    this.supportsScheduledTasks = true,
    this.supportsSubagents = true,
    this.supportsPlugins = true,
    this.supportsPresets = true,
    this.isTemporaryChat = false,
    this.hasActiveSession = true,
    this.isDarkTheme = false,
  });

  /// Derives Command Palette capabilities from the kernel-agnostic [KernelCapabilities] matrix.
  factory CommandPaletteCapabilities.fromKernel(
    KernelCapabilities kernel, {
    bool supportsTerminal = true,
    bool supportsExportMarkdown = true,
    bool supportsBackgroundJobs = true,
    bool supportsPresets = true,
    bool isTemporaryChat = false,
    bool hasActiveSession = true,
    bool isDarkTheme = false,
  }) {
    return CommandPaletteCapabilities(
      supportsWorkspaceSearch: kernel.workspaceSearch,
      supportsTerminal: supportsTerminal,
      supportsExportMarkdown: supportsExportMarkdown,
      supportsBackgroundJobs: supportsBackgroundJobs,
      supportsScheduledTasks: kernel.scheduledTasks,
      supportsSubagents: kernel.subagentStreams,
      supportsPlugins: kernel.dynamicModules || kernel.mcpServers,
      supportsPresets: supportsPresets,
      isTemporaryChat: isTemporaryChat,
      hasActiveSession: hasActiveSession,
      isDarkTheme: isDarkTheme,
    );
  }

  final bool supportsWorkspaceSearch;
  final bool supportsTerminal;
  final bool supportsExportMarkdown;
  final bool supportsBackgroundJobs;
  final bool supportsScheduledTasks;
  final bool supportsSubagents;
  final bool supportsPlugins;
  final bool supportsPresets;

  /// When true, temporary-chat zero-leak isolation is enforced across the palette.
  final bool isTemporaryChat;
  final bool hasActiveSession;
  final bool isDarkTheme;

  bool supports(CommandCapabilityFlag flag) {
    return switch (flag) {
      CommandCapabilityFlag.workspaceSearch => supportsWorkspaceSearch,
      CommandCapabilityFlag.terminal => supportsTerminal,
      CommandCapabilityFlag.exportMarkdown =>
        supportsExportMarkdown && !isTemporaryChat,
      CommandCapabilityFlag.backgroundJobs => supportsBackgroundJobs,
      CommandCapabilityFlag.scheduledTasks => supportsScheduledTasks,
      CommandCapabilityFlag.subagents => supportsSubagents,
      CommandCapabilityFlag.plugins => supportsPlugins,
      CommandCapabilityFlag.presets => supportsPresets,
    };
  }

  CommandPaletteCapabilities copyWith({
    bool? supportsWorkspaceSearch,
    bool? supportsTerminal,
    bool? supportsExportMarkdown,
    bool? supportsBackgroundJobs,
    bool? supportsScheduledTasks,
    bool? supportsSubagents,
    bool? supportsPlugins,
    bool? supportsPresets,
    bool? isTemporaryChat,
    bool? hasActiveSession,
    bool? isDarkTheme,
  }) {
    return CommandPaletteCapabilities(
      supportsWorkspaceSearch:
          supportsWorkspaceSearch ?? this.supportsWorkspaceSearch,
      supportsTerminal: supportsTerminal ?? this.supportsTerminal,
      supportsExportMarkdown:
          supportsExportMarkdown ?? this.supportsExportMarkdown,
      supportsBackgroundJobs:
          supportsBackgroundJobs ?? this.supportsBackgroundJobs,
      supportsScheduledTasks:
          supportsScheduledTasks ?? this.supportsScheduledTasks,
      supportsSubagents: supportsSubagents ?? this.supportsSubagents,
      supportsPlugins: supportsPlugins ?? this.supportsPlugins,
      supportsPresets: supportsPresets ?? this.supportsPresets,
      isTemporaryChat: isTemporaryChat ?? this.isTemporaryChat,
      hasActiveSession: hasActiveSession ?? this.hasActiveSession,
      isDarkTheme: isDarkTheme ?? this.isDarkTheme,
    );
  }
}

/// Lightweight, kernel-agnostic session record for quick jumping.
@immutable
class CommandPaletteSessionEntry {
  const CommandPaletteSessionEntry({
    required this.id,
    required this.title,
    this.workspaceName,
    this.updatedAtMs,
    this.isActive = false,
    this.isRunning = false,
    this.hasPendingApproval = false,
    this.isPinned = false,
    this.isArchived = false,
    this.isTemporary = false,
  });

  final String id;
  final String title;
  final String? workspaceName;
  final int? updatedAtMs;
  final bool isActive;
  final bool isRunning;
  final bool hasPendingApproval;
  final bool isPinned;
  final bool isArchived;
  final bool isTemporary;
}

/// Lightweight, kernel-agnostic cached workspace file record for quick preview.
@immutable
class CommandPaletteFileEntry {
  const CommandPaletteFileEntry({
    required this.path,
    required this.name,
    this.subtitle = '',
  });

  final String path;
  final String name;
  final String subtitle;
}

/// Injected action delegates decoupled from any specific agent runtime or navigation shell.
class CommandPaletteCallbacks {
  const CommandPaletteCallbacks({
    this.onNewChat,
    this.onToggleTemporaryChat,
    this.onOpenTerminal,
    this.onWorkspaceSearch,
    this.onExportMarkdown,
    this.onToggleTheme,
    this.onOpenSettings,
    this.onSelectSession,
    this.onOpenFile,
    this.onOpenBackgroundJobs,
    this.onOpenScheduledTasks,
    this.onOpenSubagents,
    this.onOpenPlugins,
    this.onOpenPresets,
  });

  final FutureOr<void> Function()? onNewChat;
  final FutureOr<void> Function()? onToggleTemporaryChat;
  final FutureOr<void> Function()? onOpenTerminal;
  final FutureOr<void> Function()? onWorkspaceSearch;
  final FutureOr<void> Function()? onExportMarkdown;
  final FutureOr<void> Function()? onToggleTheme;
  final FutureOr<void> Function()? onOpenSettings;
  final FutureOr<void> Function(String sessionId)? onSelectSession;
  final FutureOr<void> Function(String path, String name)? onOpenFile;
  final FutureOr<void> Function()? onOpenBackgroundJobs;
  final FutureOr<void> Function()? onOpenScheduledTasks;
  final FutureOr<void> Function()? onOpenSubagents;
  final FutureOr<void> Function()? onOpenPlugins;
  final FutureOr<void> Function()? onOpenPresets;
}

/// Single executable entry inside the Command Palette.
@immutable
class CommandPaletteItem {
  const CommandPaletteItem({
    required this.id,
    required this.title,
    required this.section,
    required this.icon,
    this.subtitle,
    this.keywords = const [],
    this.shortcutLabel,
    this.badgeLabel,
    this.priority = 0,
    this.timestampMs,
    this.requiredCapability,
    this.blocksInTemporaryChat = false,
    this.requiresActiveSession = false,
    this.isEphemeral = false,
    this.onExecute,
  });

  final String id;
  final String title;
  final String? subtitle;
  final CommandPaletteSection section;
  final CommandPaletteIcon icon;
  final List<String> keywords;
  final String? shortcutLabel;
  final String? badgeLabel;
  final int priority;
  final int? timestampMs;
  final CommandCapabilityFlag? requiredCapability;

  /// If true, this command is hidden while temporary-chat isolation is active.
  final bool blocksInTemporaryChat;

  /// If true, this command is only available when there is an active session.
  final bool requiresActiveSession;

  /// If true, executing this item will never be recorded into persistent recency history.
  final bool isEphemeral;
  final FutureOr<void> Function()? onExecute;
}

/// Scored fuzzy search result carrying highlight intervals for both title and subtitle.
@immutable
class CommandPaletteMatch {
  const CommandPaletteMatch({
    required this.item,
    required this.score,
    this.titleHighlights = const [],
    this.subtitleHighlights = const [],
  });

  final CommandPaletteItem item;
  final double score;
  final List<CommandHighlightSpan> titleHighlights;
  final List<CommandHighlightSpan> subtitleHighlights;
}

/// Grouped match list rendered under a single section header.
@immutable
class CommandPaletteSectionGroup {
  const CommandPaletteSectionGroup({
    required this.section,
    required this.matches,
  });

  final CommandPaletteSection section;
  final List<CommandPaletteMatch> matches;
}

/// Pure Dart fuzzy scorer supporting CJK, Latin, path segments, and Chinese pinyin initials.
abstract final class CommandPaletteFuzzyMatcher {
  /// Compact lookup mapping common Chinese UI & engineering characters to pinyin initials.
  static const Map<String, String> _cjkPinyinInitials = <String, String>{
    '一': 'y', '上': 's', '下': 'x', '不': 'b', '与': 'y', '专': 'z', '世': 's',
    '业': 'y', '东': 'd', '中': 'z', '临': 'l', '主': 'z', '举': 'j', '久': 'j',
    '义': 'y', '之': 'z', '乐': 'l', '乘': 'c', '九': 'j', '书': 's', '买': 'm',
    '乱': 'l', '了': 'l', '争': 'z', '事': 's', '二': 'e', '于': 'y', '云': 'y',
    '互': 'h', '五': 'w', '交': 'j', '产': 'c', '亮': 'l', '人': 'r', '亿': 'y',
    '仅': 'j', '今': 'j', '介': 'j', '从': 'c', '仓': 'c', '仔': 'z', '他': 't',
    '付': 'f', '代': 'd', '令': 'l', '以': 'y', '仪': 'y', '们': 'm', '任': 'r',
    '份': 'f', '企': 'q', '休': 'x', '优': 'y', '会': 'h', '伟': 'w', '传': 'c',
    '伤': 's', '伦': 'l', '伪': 'w', '位': 'w', '低': 'd', '住': 'z', '体': 't',
    '何': 'h', '余': 'y', '作': 'z', '你': 'n', '使': 's', '例': 'l', '供': 'g',
    '依': 'y', '便': 'b', '保': 'b', '信': 'x', '修': 'x', '俱': 'j', '倍': 'b',
    '倒': 'd', '候': 'h', '借': 'j', '值': 'z', '假': 'j', '偏': 'p', '做': 'z',
    '停': 't', '健': 'j', '偶': 'o', '储': 'c', '允': 'y', '元': 'y', '充': 'c',
    '先': 'x', '光': 'g', '免': 'm', '入': 'r', '全': 'q', '八': 'b', '公': 'g',
    '六': 'l', '共': 'g', '关': 'g', '兴': 'x', '其': 'q', '具': 'j', '典': 'd',
    '养': 'y', '兼': 'j', '内': 'n', '再': 'z', '写': 'x', '军': 'j', '决': 'j',
    '况': 'k', '冷': 'l', '准': 'z', '凉': 'l', '减': 'j', '凝': 'n', '几': 'j',
    '凡': 'f', '出': 'c', '击': 'j', '函': 'h', '分': 'f', '切': 'q', '划': 'h',
    '列': 'l', '初': 'c', '删': 's', '判': 'p', '利': 'l', '别': 'b', '到': 'd',
    '制': 'z', '刷': 's', '刺': 'c', '刻': 'k', '剂': 'j', '前': 'q', '副': 'f',
    '力': 'l', '劝': 'q', '办': 'b', '功': 'g', '加': 'j', '务': 'w', '动': 'd',
    '助': 'z', '努': 'n', '劲': 'j', '劳': 'l', '势': 's', '勤': 'q', '勾': 'g',
    '包': 'b', '匆': 'c', '化': 'h', '北': 'b', '区': 'q', '医': 'y', '十': 's',
    '千': 'q', '升': 's', '午': 'w', '半': 'b', '华': 'h', '协': 'x', '单': 'd',
    '卖': 'm', '南': 'n', '博': 'b', '占': 'z', '卡': 'k', '印': 'y', '危': 'w',
    '即': 'j', '却': 'q', '卷': 'j', '厂': 'c', '历': 'l', '压': 'y', '原': 'y',
    '去': 'q', '参': 'c', '又': 'y', '及': 'j', '友': 'y', '双': 's', '反': 'f',
    '发': 'f', '取': 'q', '受': 's', '变': 'b', '口': 'k', '古': 'g', '句': 'j',
    '另': 'l', '只': 'z', '叫': 'j', '召': 'z', '可': 'k', '台': 't', '史': 's',
    '右': 'y', '叶': 'y', '号': 'h', '司': 's', '合': 'h', '吉': 'j', '同': 't',
    '名': 'm', '后': 'h', '向': 'x', '吗': 'm', '君': 'j', '否': 'f', '吧': 'b',
    '含': 'h', '启': 'q', '吸': 'x', '告': 'g', '员': 'y', '周': 'z', '味': 'w',
    '呼': 'h', '命': 'm', '和': 'h', '品': 'p', '哈': 'h', '响': 'x', '商': 's',
    '唤': 'h', '善': 's', '喜': 'x', '器': 'q', '四': 's', '回': 'h', '因': 'y',
    '团': 't', '园': 'y', '困': 'k', '围': 'w', '固': 'g', '国': 'g', '图': 't',
    '圆': 'y', '圈': 'q', '土': 't', '在': 'z', '地': 'd', '场': 'c', '均': 'j',
    '坏': 'h', '坐': 'z', '块': 'k', '坚': 'j', '坛': 't', '型': 'x', '垒': 'l',
    '培': 'p', '基': 'j', '堂': 't', '堆': 'd', '塑': 's', '塔': 't', '填': 't',
    '境': 'j', '增': 'z', '墨': 'm', '壁': 'b', '声': 's', '处': 'c', '备': 'b',
    '复': 'f', '外': 'w', '多': 'd', '夜': 'y', '够': 'g', '大': 'd', '天': 't',
    '太': 't', '夫': 'f', '央': 'y', '失': 's', '头': 't', '奇': 'q', '套': 't',
    '奥': 'a', '好': 'h', '如': 'r', '始': 's', '委': 'w', '字': 'z', '存': 'c',
    '季': 'j', '学': 'x', '它': 't', '安': 'a', '完': 'w', '宏': 'h', '官': 'g',
    '定': 'd', '宜': 'y', '宝': 'b', '实': 's', '审': 's', '客': 'k', '宣': 'x',
    '室': 's', '宫': 'g', '害': 'h', '家': 'j', '容': 'r', '宽': 'k', '宾': 'b',
    '宿': 's', '密': 'm', '富': 'f', '寒': 'h', '察': 'c', '对': 'd', '寻': 'x',
    '导': 'd', '封': 'f', '射': 's', '将': 'j', '尊': 'z', '小': 'x', '少': 's',
    '尔': 'e', '尖': 'j', '尚': 's', '尝': 'c', '尤': 'y', '就': 'j', '尺': 'c',
    '尽': 'j', '尾': 'w', '局': 'j', '层': 'c', '居': 'j', '屈': 'q', '屋': 'w',
    '屏': 'p', '展': 'z', '属': 's', '山': 's', '岁': 's', '岛': 'd', '岩': 'y',
    '峰': 'f', '川': 'c', '工': 'g', '左': 'z', '巧': 'q', '巨': 'j', '差': 'c',
    '己': 'j', '已': 'y', '市': 's', '布': 'b', '师': 's', '希': 'x', '帐': 'z',
    '帖': 't', '带': 'd', '帧': 'z', '帮': 'b', '常': 'c', '幅': 'f', '幕': 'm',
    '干': 'g', '平': 'p', '年': 'n', '并': 'b', '幸': 'x', '幻': 'h', '广': 'g',
    '庆': 'q', '床': 'c', '序': 'x', '库': 'k', '应': 'y', '底': 'd', '店': 'd',
    '度': 'd', '座': 'z', '庭': 't', '康': 'k', '延': 'y', '建': 'j', '开': 'k',
    '异': 'y', '弃': 'q', '弄': 'n', '式': 's', '引': 'y', '张': 'z', '弹': 't',
    '强': 'q', '归': 'g', '当': 'd', '录': 'l', '形': 'x', '彩': 'c', '影': 'y',
    '往': 'w', '待': 'd', '很': 'h', '律': 'l', '徐': 'x', '径': 'j', '徒': 't',
    '得': 'd', '循': 'x', '微': 'w', '德': 'd', '心': 'x', '必': 'b', '忆': 'y',
    '志': 'z', '忘': 'w', '忙': 'm', '忠': 'z', '快': 'k', '念': 'n', '忽': 'h',
    '态': 't', '怎': 'z', '思': 's', '急': 'j', '性': 'x', '总': 'z', '恋': 'l',
    '恐': 'k', '恒': 'h', '恢': 'h', '息': 'x', '恰': 'q', '恶': 'e', '悄': 'q',
    '悉': 'x', '悔': 'h', '悬': 'x', '情': 'q', '惊': 'j', '想': 'x', '意': 'y',
    '感': 'g', '慢': 'm', '惯': 'g', '慧': 'h', '愿': 'y', '慈': 'c', '慎': 's',
    '成': 'c', '我': 'w', '或': 'h', '战': 'z', '截': 'j', '户': 'h', '房': 'f',
    '所': 's', '手': 's', '才': 'c', '打': 'd', '托': 't', '扣': 'k', '执': 'z',
    '扩': 'k', '扫': 's', '扬': 'y', '批': 'p', '找': 'z', '承': 'c', '技': 'j',
    '抄': 'c', '把': 'b', '抑': 'y', '抓': 'z', '投': 't', '抗': 'k', '折': 'z',
    '抛': 'p', '护': 'h', '报': 'b', '抵': 'd', '抹': 'm', '抽': 'c', '拆': 'c',
    '拉': 'l', '拍': 'p', '拒': 'j', '拓': 't', '拔': 'b', '拖': 't', '招': 'z',
    '拜': 'b', '拟': 'n', '拥': 'y', '择': 'z', '括': 'k', '拼': 'p', '拾': 's',
    '拿': 'n', '持': 'c', '挂': 'g', '指': 'z', '按': 'a', '挑': 't', '挖': 'w',
    '挡': 'd', '挣': 'z', '挤': 'j', '挥': 'h', '挪': 'n', '振': 'z', '挺': 't',
    '捕': 'b', '损': 's', '换': 'h', '据': 'j', '捷': 'j', '授': 's', '掉': 'd',
    '掌': 'z', '排': 'p', '探': 't', '接': 'j', '控': 'k', '推': 't', '掩': 'y',
    '措': 'c', '描': 'm', '提': 't', '插': 'c', '搜': 's', '搭': 'd', '摄': 's',
    '摆': 'b', '摇': 'y', '摘': 'z', '摩': 'm', '播': 'b', '操': 'c', '支': 'z',
    '收': 's', '改': 'g', '攻': 'g', '放': 'f', '政': 'z', '故': 'g', '效': 'x',
    '敏': 'm', '救': 'j', '教': 'j', '散': 's', '数': 's', '整': 'z', '文': 'w',
    '料': 'l', '斜': 'x', '斥': 'c', '断': 'd', '斯': 's', '新': 'x', '方': 'f',
    '施': 's', '旁': 'p', '旅': 'l', '旋': 'x', '族': 'z', '旗': 'q', '无': 'w',
    '既': 'j', '日': 'r', '旧': 'j', '早': 'z', '时': 's', '明': 'm', '易': 'y',
    '星': 'x', '映': 'y', '春': 'c', '昨': 'z', '昭': 'z', '是': 's', '显': 'x',
    '晋': 'j', '晒': 's', '晓': 'x', '晚': 'w', '晨': 'c', '普': 'p', '景': 'j',
    '晴': 'q', '晶': 'j', '智': 'z', '暂': 'z', '暖': 'n', '暗': 'a', '暴': 'b',
    '曲': 'q', '更': 'g', '曾': 'c', '替': 't', '最': 'z', '月': 'y', '有': 'y',
    '朋': 'p', '服': 'f', '朗': 'l', '望': 'w', '朝': 'c', '期': 'q', '木': 'm',
    '未': 'w', '末': 'm', '本': 'b', '术': 's', '机': 'j', '杂': 'z', '权': 'q',
    '杆': 'g', '条': 't', '来': 'l', '杨': 'y', '极': 'j', '构': 'g', '析': 'x',
    '林': 'l', '果': 'g', '枝': 'z', '枢': 's', '标': 'b', '栈': 'z', '栏': 'l',
    '树': 's', '校': 'x', '样': 'y', '核': 'h', '根': 'g', '格': 'g', '框': 'k',
    '案': 'a', '桌': 'z', '档': 'd', '桥': 'q', '梦': 'm', '检': 'j', '棉': 'm',
    '棒': 'b', '棚': 'p', '森': 's', '椅': 'y', '植': 'z', '概': 'g', '榜': 'b',
    '模': 'm', '横': 'h', '次': 'c', '欢': 'h', '欧': 'o', '欲': 'y', '款': 'k',
    '止': 'z', '正': 'z', '此': 'c', '步': 'b', '武': 'w', '歧': 'q', '歪': 'w',
    '死': 's', '残': 'c', '段': 'd', '毁': 'h', '每': 'm', '比': 'b', '毛': 'm',
    '毫': 'h', '民': 'm', '气': 'q', '氧': 'y', '水': 's', '永': 'y', '求': 'q',
    '汇': 'h', '汉': 'h', '污': 'w', '江': 'j', '池': 'c', '汤': 't', '没': 'm',
    '沉': 'c', '沙': 's', '沟': 'g', '油': 'y', '治': 'z', '沿': 'y', '泉': 'q',
    '法': 'f', '泛': 'f', '泡': 'p', '波': 'b', '注': 'z', '泰': 't', '泳': 'y',
    '洋': 'y', '洗': 'x', '洞': 'd', '津': 'j', '洪': 'h', '活': 'h', '派': 'p',
    '流': 'l', '浅': 'q', '测': 'c', '济': 'j', '浏': 'l', '浑': 'h', '浓': 'n',
    '浮': 'f', '海': 'h', '涂': 't', '消': 'x', '涉': 's', '涌': 'y', '液': 'y',
    '涵': 'h', '深': 's', '混': 'h', '清': 'q', '渐': 'j', '渡': 'd', '游': 'y',
    '港': 'g', '湖': 'h', '湾': 'w', '源': 'y', '滤': 'l', '满': 'm', '演': 'y',
    '漏': 'l', '激': 'j', '火': 'h', '灭': 'm', '灯': 'd', '灰': 'h', '灵': 'l',
    '灿': 'c', '炉': 'l', '点': 'd', '炼': 'l', '烂': 'l', '热': 'r', '焦': 'j',
    '然': 'r', '照': 'z', '熔': 'r', '熟': 's', '燃': 'r', '爆': 'b', '爱': 'a',
    '片': 'p', '版': 'b', '牌': 'p', '物': 'w', '特': 't', '状': 'z', '独': 'd',
    '猛': 'm', '猜': 'c', '率': 'l', '王': 'w', '玩': 'w', '环': 'h', '现': 'x',
    '玻': 'b', '珍': 'z', '珠': 'z', '班': 'b', '球': 'q', '理': 'l', '瑞': 'r',
    '璃': 'l', '瓦': 'w', '瓶': 'p', '甜': 't', '生': 's', '用': 'y', '田': 't',
    '由': 'y', '申': 's', '电': 'd', '男': 'n', '画': 'h', '畅': 'c', '界': 'j',
    '留': 'l', '略': 'l', '番': 'f', '疑': 'y', '疗': 'l', '痕': 'h', '痛': 't',
    '登': 'd', '白': 'b', '百': 'b', '的': 'd', '皆': 'j', '皇': 'h', '皮': 'p',
    '益': 'y', '监': 'j', '盒': 'h', '盖': 'g', '盘': 'p', '盛': 's', '盟': 'm',
    '目': 'm', '直': 'z', '相': 'x', '盼': 'p', '盾': 'd', '省': 's', '眉': 'm',
    '看': 'k', '真': 'z', '眠': 'm', '眼': 'y', '着': 'z', '睛': 'j', '睡': 's',
    '督': 'd', '瞬': 's', '知': 'z', '短': 'd', '石': 's', '矿': 'k', '码': 'm',
    '研': 'y', '破': 'p', '硬': 'y', '确': 'q', '碎': 's', '磁': 'c', '磨': 'm',
    '示': 's', '社': 's', '神': 's', '票': 'p', '禁': 'j', '福': 'f', '离': 'l',
    '秀': 'x', '私': 's', '秋': 'q', '种': 'z', '科': 'k', '秒': 'm', '秘': 'm',
    '租': 'z', '称': 'c', '移': 'y', '程': 'c', '稀': 'x', '稍': 's', '稳': 'w',
    '稿': 'g', '空': 'k', '穿': 'c', '突': 't', '窗': 'c', '立': 'l', '站': 'z',
    '竞': 'j', '竟': 'j', '章': 'z', '端': 'd', '笔': 'b', '符': 'f', '第': 'd',
    '等': 'd', '筑': 'z', '策': 'c', '答': 'd', '筛': 's', '简': 'j', '算': 's',
    '管': 'g', '箭': 'j', '箱': 'x', '篇': 'p', '精': 'j', '系': 'x', '素': 's',
    '索': 's', '紧': 'j', '紫': 'z', '累': 'l', '繁': 'f', '纠': 'j', '红': 'h',
    '纤': 'x', '约': 'y', '级': 'j', '纪': 'j', '纯': 'c', '纲': 'g', '纳': 'n',
    '纵': 'z', '纷': 'f', '纸': 'z', '纹': 'w', '纺': 'f', '纽': 'n', '线': 'x',
    '练': 'l', '组': 'z', '细': 'x', '织': 'z', '终': 'z', '经': 'j', '结': 'j',
    '绕': 'r', '绘': 'h', '给': 'g', '绝': 'j', '统': 't', '继': 'j', '绩': 'j',
    '续': 'x', '维': 'w', '综': 'z', '绿': 'l', '缓': 'h', '编': 'b', '缩': 's',
    '缴': 'j', '网': 'w', '罗': 'l', '置': 'z', '署': 's', '美': 'm', '群': 'q',
    '翻': 'f', '翼': 'y', '老': 'l', '考': 'k', '者': 'z', '而': 'e', '耐': 'n',
    '耗': 'h', '耳': 'e', '联': 'l', '聚': 'j', '聪': 'c', '肉': 'r', '肯': 'k',
    '育': 'y', '背': 'b', '胜': 's', '能': 'n', '脉': 'm', '脚': 'j', '脱': 't',
    '脸': 'l', '脑': 'n', '膨': 'p', '自': 'z', '至': 'z', '致': 'z', '舍': 's',
    '航': 'h', '般': 'b', '良': 'l', '色': 's', '艺': 'y', '节': 'j', '范': 'f',
    '草': 'c', '荣': 'r', '药': 'y', '获': 'h', '落': 'l', '著': 'z', '蓝': 'l',
    '藏': 'c', '虚': 'x', '融': 'r', '行': 'x', '衍': 'y', '衔': 'x', '补': 'b',
    '表': 'b', '袋': 'd', '装': 'z', '裸': 'l', '要': 'y', '覆': 'f', '见': 'j',
    '观': 'g', '规': 'g', '视': 's', '览': 'l', '觉': 'j', '解': 'j', '触': 'c',
    '言': 'y', '计': 'j', '订': 'd', '认': 'r', '讨': 't', '让': 'r', '训': 'x',
    '议': 'y', '讯': 'x', '记': 'j', '讲': 'j', '许': 'x', '论': 'l', '设': 's',
    '访': 'f', '证': 'z', '评': 'p', '识': 's', '诉': 's', '词': 'c', '译': 'y',
    '试': 's', '诗': 's', '话': 'h', '该': 'g', '详': 'x', '语': 'y', '误': 'w',
    '说': 's', '请': 'q', '诸': 'z', '读': 'd', '课': 'k', '谁': 's', '调': 't',
    '谈': 't', '谋': 'm', '谢': 'x', '谨': 'j', '谱': 'p', '谷': 'g', '豆': 'd',
    '象': 'x', '豪': 'h', '貌': 'm', '贝': 'b', '负': 'f', '贡': 'g', '财': 'c',
    '责': 'z', '质': 'z', '账': 'z', '货': 'h', '购': 'g', '贯': 'g', '贴': 't',
    '贵': 'g', '费': 'f', '资': 'z', '赋': 'f', '赏': 's', '赞': 'z', '赠': 'z',
    '赢': 'y', '赤': 'c', '走': 'z', '赴': 'f', '起': 'q', '超': 'c', '越': 'y',
    '趋': 'q', '足': 'z', '跃': 'y', '距': 'j', '跟': 'g', '跨': 'k', '路': 'l',
    '跳': 't', '踏': 't', '踪': 'z', '身': 's', '轨': 'g', '转': 'z', '轮': 'l',
    '软': 'r', '轻': 'q', '载': 'z', '较': 'j', '辅': 'f', '辑': 'j', '输': 's',
    '辨': 'b', '边': 'b', '达': 'd', '迁': 'q', '过': 'g', '迈': 'm', '迎': 'y',
    '运': 'y', '近': 'j', '返': 'f', '还': 'h', '这': 'z', '进': 'j', '远': 'y',
    '违': 'w', '连': 'l', '迟': 'c', '追': 'z', '退': 't', '送': 's', '适': 's',
    '逃': 't', '选': 'x', '透': 't', '逐': 'z', '递': 'd', '途': 't', '通': 't',
    '逛': 'g', '速': 's', '造': 'z', '逢': 'f', '逻': 'l', '逼': 'b', '遇': 'y',
    '遍': 'b', '道': 'd', '遗': 'y', '遥': 'y', '避': 'b', '邀': 'y', '那': 'n',
    '邻': 'l', '部': 'b', '都': 'd', '配': 'p', '醒': 'x', '采': 'c', '释': 's',
    '里': 'l', '重': 'z', '野': 'y', '量': 'l', '金': 'j', '针': 'z', '钉': 'd',
    '钟': 'z', '钢': 'g', '钥': 'y', '钩': 'g', '钱': 'q', '铁': 't', '铃': 'l',
    '铅': 'q', '银': 'y', '铺': 'p', '链': 'l', '销': 'x', '锁': 's', '错': 'c',
    '锡': 'x', '锦': 'j', '键': 'j', '镜': 'j', '长': 'c', '门': 'm', '闪': 's',
    '闭': 'b', '问': 'w', '闲': 'x', '间': 'j', '闷': 'm', '闹': 'n', '闻': 'w',
    '阀': 'f', '阅': 'y', '防': 'f', '阳': 'y', '阴': 'y', '阵': 'z', '阶': 'j',
    '阻': 'z', '附': 'f', '际': 'j', '陆': 'l', '陈': 'c', '降': 'j', '限': 'x',
    '院': 'y', '除': 'c', '险': 'x', '陪': 'p', '隐': 'y', '隔': 'g', '障': 'z',
    '随': 's', '难': 'n', '集': 'j', '雨': 'y', '雪': 'x', '零': 'l',
    '雷': 'l', '雾': 'w', '需': 'x', '震': 'z', '露': 'l', '霸': 'b', '青': 'q',
    '静': 'j', '非': 'f', '靠': 'k', '面': 'm', '革': 'g', '靶': 'b', '音': 'y',
    '韵': 'y', '页': 'y', '顶': 'd', '项': 'x', '顺': 's', '须': 'x', '顽': 'w',
    '顾': 'g', '顿': 'd', '预': 'y', '领': 'l', '颇': 'p', '频': 'p', '题': 't',
    '颜': 'y', '额': 'e', '风': 'f', '飘': 'p', '飞': 'f', '食': 's', '首': 's',
    '香': 'x', '马': 'm', '驱': 'q', '驻': 'z', '驾': 'j', '验': 'y', '骑': 'q',
    '高': 'g', '魔': 'm', '鱼': 'y', '鲜': 'x', '鸣': 'm', '黄': 'h', '黎': 'l',
    '黑': 'h', '默': 'm', '鼓': 'g', '齐': 'q', '龙': 'l', '聊': 'l', '诊': 'z',
    '胶': 'j', '囊': 'n', '锚': 'm', '渲': 'x', '染': 'r',
    '拽': 'z', '嵌': 'q', '溃': 'k', '崩': 'b',
  };

  /// Computes a normalized pinyin-initial projection aligned 1-to-1 with [text] code units.
  static String toPinyinInitials(String text) {
    final buf = StringBuffer();
    for (var i = 0; i < text.length; i++) {
      final ch = text[i];
      final initial = _cjkPinyinInitials[ch];
      buf.write(initial ?? ch.toLowerCase());
    }
    return buf.toString();
  }

  /// Scores [query] against [text] (direct text + optional pinyin initials) and returns
  /// highlight spans relative to [text]. Returns `null` if [query] does not match.
  static ({double score, List<CommandHighlightSpan> highlights})? matchText(
    String text,
    String query,
  ) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      return (score: 0.0, highlights: const []);
    }
    if (text.isEmpty) return null;

    final tokens = trimmed
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList(growable: false);
    if (tokens.isEmpty) {
      return (score: 0.0, highlights: const []);
    }

    final lowerText = text.toLowerCase();
    final pinyinText = toPinyinInitials(text);
    final allSpans = <CommandHighlightSpan>[];
    var totalScore = 0.0;

    for (final token in tokens) {
      final direct = _matchSingleToken(lowerText, text, token, isPinyin: false);
      ({double score, List<CommandHighlightSpan> highlights})? best = direct;

      if (_isAsciiAlphaNumeric(token) && pinyinText != lowerText) {
        final pinyin = _matchSingleToken(pinyinText, text, token, isPinyin: true);
        if (pinyin != null) {
          final adjustedPinyin = (
            score: pinyin.score * 0.92,
            highlights: pinyin.highlights,
          );
          if (best == null || adjustedPinyin.score > best.score) {
            best = adjustedPinyin;
          }
        }
      }

      if (best == null) return null;
      totalScore += best.score;
      allSpans.addAll(best.highlights);
    }

    return (
      score: totalScore / tokens.length,
      highlights: mergeHighlights(allSpans, text.length),
    );
  }

  static bool _isAsciiAlphaNumeric(String value) {
    for (var i = 0; i < value.length; i++) {
      final code = value.codeUnitAt(i);
      final isLower = code >= 97 && code <= 122;
      final isDigit = code >= 48 && code <= 57;
      if (!isLower && !isDigit) return false;
    }
    return value.isNotEmpty;
  }

  static ({double score, List<CommandHighlightSpan> highlights})?
      _matchSingleToken(
    String candidateLower,
    String originalText,
    String token, {
    required bool isPinyin,
  }) {
    // 1. Exact full match
    if (candidateLower == token) {
      return (
        score: 140.0,
        highlights: [(start: 0, end: originalText.length)],
      );
    }

    // 2. Prefix match
    if (candidateLower.startsWith(token)) {
      final coverage = token.length / math.max(1, candidateLower.length);
      return (
        score: 112.0 + coverage * 18.0,
        highlights: [(start: 0, end: math.min(token.length, originalText.length))],
      );
    }

    // 3. Contiguous substring match (preferring word/path boundaries)
    final bestSubIdx = _findBestSubstringIndex(candidateLower, originalText, token);
    if (bestSubIdx >= 0) {
      final boundaryBonus = _isWordBoundary(originalText, bestSubIdx) ? 14.0 : 0.0;
      final positionPenalty = math.min(18.0, bestSubIdx * 0.45);
      final coverage = token.length / math.max(1, candidateLower.length);
      return (
        score: 84.0 + boundaryBonus + coverage * 14.0 - positionPenalty,
        highlights: [
          (
            start: bestSubIdx,
            end: math.min(bestSubIdx + token.length, originalText.length),
          ),
        ],
      );
    }

    // 4. Ordered subsequence fuzzy match
    final indices = _findSubsequenceIndices(candidateLower, originalText, token);
    if (indices == null) return null;

    var consecutiveCount = 0;
    var boundaryHits = 0;
    for (var i = 0; i < indices.length; i++) {
      final idx = indices[i];
      if (_isWordBoundary(originalText, idx)) boundaryHits++;
      if (i > 0 && indices[i] == indices[i - 1] + 1) consecutiveCount++;
    }
    final spanLength = indices.last - indices.first + 1;
    final compactness = token.length / math.max(1, spanLength);
    final leadPenalty = math.min(12.0, indices.first * 0.35);
    final pinyinPenalty = isPinyin ? 2.0 : 0.0;
    final score = 52.0 +
        compactness * 16.0 +
        consecutiveCount * 3.5 +
        boundaryHits * 4.5 -
        leadPenalty -
        pinyinPenalty;

    final spans = [
      for (final idx in indices) (start: idx, end: idx + 1),
    ];
    return (
      score: math.max(1.0, score),
      highlights: mergeHighlights(spans, originalText.length),
    );
  }

  static int _findBestSubstringIndex(
    String candidateLower,
    String originalText,
    String token,
  ) {
    var idx = candidateLower.indexOf(token);
    if (idx < 0) return -1;
    var bestIdx = idx;
    var bestIsBoundary = _isWordBoundary(originalText, idx);
    while (!bestIsBoundary) {
      idx = candidateLower.indexOf(token, idx + 1);
      if (idx < 0) break;
      if (_isWordBoundary(originalText, idx)) {
        bestIdx = idx;
        bestIsBoundary = true;
      }
    }
    return bestIdx;
  }

  static List<int>? _findSubsequenceIndices(
    String candidateLower,
    String originalText,
    String token,
  ) {
    // Prefer matching at word boundaries when multiple candidate characters exist.
    final result = <int>[];
    var searchStart = 0;
    for (var tIdx = 0; tIdx < token.length; tIdx++) {
      final target = token[tIdx];
      var foundAt = -1;
      var firstMatch = -1;
      for (var cIdx = searchStart; cIdx < candidateLower.length; cIdx++) {
        if (candidateLower[cIdx] == target) {
          if (firstMatch < 0) firstMatch = cIdx;
          final isAdjacent = result.isNotEmpty && cIdx == result.last + 1;
          if (isAdjacent || _isWordBoundary(originalText, cIdx)) {
            foundAt = cIdx;
            break;
          }
        }
      }
      final chosen = foundAt >= 0 ? foundAt : firstMatch;
      if (chosen < 0) return null;
      result.add(chosen);
      searchStart = chosen + 1;
    }
    return result;
  }

  static bool _isWordBoundary(String text, int index) {
    if (index <= 0) return true;
    final prev = text[index - 1];
    final cur = text[index];
    if (prev == ' ' ||
        prev == '/' ||
        prev == '\\' ||
        prev == '_' ||
        prev == '-' ||
        prev == '.' ||
        prev == ':') {
      return true;
    }
    // camelCase transition
    final prevCode = prev.codeUnitAt(0);
    final curCode = cur.codeUnitAt(0);
    final prevLower = prevCode >= 97 && prevCode <= 122;
    final curUpper = curCode >= 65 && curCode <= 90;
    return prevLower && curUpper;
  }

  /// Merges overlapping or adjacent highlight spans into canonical sorted intervals.
  static List<CommandHighlightSpan> mergeHighlights(
    List<CommandHighlightSpan> raw,
    int maxLength,
  ) {
    if (raw.isEmpty || maxLength <= 0) return const [];
    final normalized = <CommandHighlightSpan>[];
    for (final span in raw) {
      final s = span.start.clamp(0, maxLength);
      final e = span.end.clamp(0, maxLength);
      if (s < e) {
        normalized.add((start: s, end: e));
      }
    }
    if (normalized.isEmpty) return const [];
    normalized.sort((a, b) {
      final cmp = a.start.compareTo(b.start);
      return cmp != 0 ? cmp : a.end.compareTo(b.end);
    });
    final merged = <CommandHighlightSpan>[normalized.first];
    for (var i = 1; i < normalized.length; i++) {
      final cur = normalized[i];
      final last = merged.last;
      if (cur.start <= last.end) {
        merged[merged.length - 1] = (
          start: last.start,
          end: math.max(last.end, cur.end),
        );
      } else {
        merged.add(cur);
      }
    }
    return List<CommandHighlightSpan>.unmodifiable(merged);
  }
}

/// Kernel-agnostic Command Palette registry with dynamic capability filtering,
/// temporary-chat zero-leak isolation, and grouped fuzzy search.
class CommandPaletteRegistry {
  CommandPaletteRegistry({
    List<CommandPaletteItem> items = const [],
    List<String> recentCommandIds = const [],
  })  : _items = List<CommandPaletteItem>.from(items),
        _recentCommandIds = List<String>.from(recentCommandIds);

  final List<CommandPaletteItem> _items;
  final List<String> _recentCommandIds;

  /// Read-only view of all registered items before capability filtering.
  List<CommandPaletteItem> get items => List<CommandPaletteItem>.unmodifiable(_items);

  /// Read-only view of recorded non-ephemeral command usage history (most recent first).
  List<String> get recentCommandIds =>
      List<String>.unmodifiable(_recentCommandIds);

  /// Replaces all registered items cleanly.
  void replaceAll(Iterable<CommandPaletteItem> nextItems) {
    _items
      ..clear()
      ..addAll(nextItems);
  }

  /// Registers or updates a single item by [CommandPaletteItem.id].
  void register(CommandPaletteItem item) {
    final idx = _items.indexWhere((existing) => existing.id == item.id);
    if (idx >= 0) {
      _items[idx] = item;
    } else {
      _items.add(item);
    }
  }

  /// Records usage for recency boosting.
  ///
  /// Temporary-chat zero-leak guard: never writes to history while
  /// [capabilities.isTemporaryChat] is true or when [item.isEphemeral] is true.
  void recordUsage(
    CommandPaletteItem item, {
    required CommandPaletteCapabilities capabilities,
    int maxHistory = 24,
  }) {
    if (capabilities.isTemporaryChat || item.isEphemeral) {
      return;
    }
    _recentCommandIds.remove(item.id);
    _recentCommandIds.insert(0, item.id);
    if (_recentCommandIds.length > maxHistory) {
      _recentCommandIds.removeRange(maxHistory, _recentCommandIds.length);
    }
  }

  /// Builds the standard 4-section GrassBag command catalog purely from generic capabilities,
  /// session DTOs, cached file DTOs, and injected callbacks.
  static List<CommandPaletteItem> buildDefaultItems({
    required CommandPaletteCapabilities capabilities,
    required CommandPaletteCallbacks callbacks,
    List<CommandPaletteSessionEntry> sessions = const [],
    List<CommandPaletteFileEntry> files = const [],
    bool isApplePlatform = true,
  }) {
    String shortcut(String apple, String nonApple) =>
        isApplePlatform ? apple : nonApple;

    final result = <CommandPaletteItem>[
      // 1. Quick Actions
      CommandPaletteItem(
        id: 'action:new-chat',
        title: '新建对话',
        subtitle: '开启一个干净的全新对话',
        section: CommandPaletteSection.quickActions,
        icon: CommandPaletteIcon.newChat,
        keywords: const ['new', 'chat', 'session', 'xinjian', 'duihua', 'xjdh'],
        shortcutLabel: shortcut('⌘N', 'Ctrl+N'),
        priority: 100,
        onExecute: callbacks.onNewChat,
      ),
      CommandPaletteItem(
        id: 'action:toggle-temporary-chat',
        title: capabilities.isTemporaryChat ? '退出临时聊天' : '切换临时聊天',
        subtitle: capabilities.isTemporaryChat
            ? '结束当前无痕会话并返回常规模式'
            : '无痕会话 · 不写入历史记录',
        section: CommandPaletteSection.quickActions,
        icon: CommandPaletteIcon.temporaryChat,
        keywords: const [
          'temporary',
          'ephemeral',
          'incognito',
          'privacy',
          'linshi',
          'liaotian',
          'lslt',
        ],
        badgeLabel: capabilities.isTemporaryChat ? '已开启' : null,
        shortcutLabel: shortcut('⇧⌘T', 'Ctrl+Shift+T'),
        priority: 95,
        isEphemeral: true,
        onExecute: callbacks.onToggleTemporaryChat,
      ),
      CommandPaletteItem(
        id: 'action:open-terminal',
        title: '打开终端',
        subtitle: '进入交互式命令行终端',
        section: CommandPaletteSection.quickActions,
        icon: CommandPaletteIcon.terminal,
        keywords: const ['terminal', 'shell', 'cli', 'console', 'zhongduan', 'zd'],
        shortcutLabel: shortcut('⌘J', 'Ctrl+J'),
        priority: 90,
        requiredCapability: CommandCapabilityFlag.terminal,
        onExecute: callbacks.onOpenTerminal,
      ),
      CommandPaletteItem(
        id: 'action:workspace-search',
        title: '工作区搜索',
        subtitle: '浏览并筛选当前工作区文件',
        section: CommandPaletteSection.quickActions,
        icon: CommandPaletteIcon.workspaceSearch,
        keywords: const [
          'workspace',
          'search',
          'find',
          'files',
          'gongzuoqu',
          'sousuo',
          'gzqss',
        ],
        shortcutLabel: shortcut('⇧⌘F', 'Ctrl+Shift+F'),
        priority: 86,
        requiredCapability: CommandCapabilityFlag.workspaceSearch,
        onExecute: callbacks.onWorkspaceSearch,
      ),
      CommandPaletteItem(
        id: 'action:export-markdown',
        title: '导出 Markdown',
        subtitle: '将当前对话导出为标准 GFM 文档',
        section: CommandPaletteSection.quickActions,
        icon: CommandPaletteIcon.exportMarkdown,
        keywords: const ['export', 'markdown', 'md', 'gfm', 'daochu', 'dc'],
        shortcutLabel: shortcut('⇧⌘E', 'Ctrl+Shift+E'),
        priority: 82,
        requiredCapability: CommandCapabilityFlag.exportMarkdown,
        blocksInTemporaryChat: true,
        requiresActiveSession: true,
        onExecute: callbacks.onExportMarkdown,
      ),
      CommandPaletteItem(
        id: 'action:toggle-theme',
        title: capabilities.isDarkTheme ? '切换为浅色主题' : '切换为深色主题',
        subtitle: '即时切换外观明暗模式',
        section: CommandPaletteSection.quickActions,
        icon: capabilities.isDarkTheme
            ? CommandPaletteIcon.themeLight
            : CommandPaletteIcon.themeDark,
        keywords: const [
          'theme',
          'dark',
          'light',
          'appearance',
          'zhuti',
          'shense',
          'qianse',
          'qhzt',
        ],
        priority: 76,
        onExecute: callbacks.onToggleTheme,
      ),
      CommandPaletteItem(
        id: 'action:open-settings',
        title: '打开设置',
        subtitle: '外观、模型、主机与偏好设置',
        section: CommandPaletteSection.quickActions,
        icon: CommandPaletteIcon.settings,
        keywords: const ['settings', 'preferences', 'config', 'shezhi', 'sz'],
        shortcutLabel: shortcut('⌘,', 'Ctrl+,'),
        priority: 72,
        onExecute: callbacks.onOpenSettings,
      ),
    ];

    // 2. Recent Sessions (sorted by recent activity, excluding temporary sessions)
    final visibleSessions = sessions
        .where((s) => !s.isTemporary && !s.isArchived)
        .toList(growable: false)
      ..sort((a, b) {
        if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
        if (a.hasPendingApproval != b.hasPendingApproval) {
          return a.hasPendingApproval ? -1 : 1;
        }
        final tsA = a.updatedAtMs ?? 0;
        final tsB = b.updatedAtMs ?? 0;
        if (tsA != tsB) return tsB.compareTo(tsA);
        if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
        return a.title.compareTo(b.title);
      });

    for (var i = 0; i < visibleSessions.length; i++) {
      final session = visibleSessions[i];
      final title = session.title.trim().isEmpty ? '未命名会话' : session.title.trim();
      final badge = session.hasPendingApproval
          ? '待确认'
          : (session.isRunning
              ? '运行中'
              : (session.isActive ? '当前' : null));
      final icon = session.hasPendingApproval
          ? CommandPaletteIcon.sessionPending
          : (session.isRunning
              ? CommandPaletteIcon.sessionRunning
              : (session.isPinned
                  ? CommandPaletteIcon.sessionPinned
                  : CommandPaletteIcon.session));
      result.add(
        CommandPaletteItem(
          id: 'session:${session.id}',
          title: title,
          subtitle: session.workspaceName?.trim().isNotEmpty == true
              ? session.workspaceName!.trim()
              : '近期会话',
          section: CommandPaletteSection.recentSessions,
          icon: icon,
          keywords: [
            session.id,
            if (session.workspaceName != null) session.workspaceName!,
            'session',
            'huihua',
          ],
          badgeLabel: badge,
          priority: math.max(1, 60 - i),
          timestampMs: session.updatedAtMs,
          onExecute: callbacks.onSelectSession == null
              ? null
              : () => callbacks.onSelectSession!(session.id),
        ),
      );
    }

    // 3. Cached Workspace Files
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      result.add(
        CommandPaletteItem(
          id: 'file:${file.path}',
          title: file.name,
          subtitle: file.path,
          section: CommandPaletteSection.workspaceFiles,
          icon: _classifyFileIcon(file.name),
          keywords: [
            file.path,
            if (file.subtitle.isNotEmpty) file.subtitle,
            'file',
            'wenjian',
          ],
          priority: math.max(1, 40 - i),
          onExecute: callbacks.onOpenFile == null
              ? null
              : () => callbacks.onOpenFile!(file.path, file.name),
        ),
      );
    }

    // 4. Feature Centers
    result.addAll([
      CommandPaletteItem(
        id: 'feature:jobs',
        title: '后台任务',
        subtitle: '查看运行中的任务与执行日志',
        section: CommandPaletteSection.featureCenters,
        icon: CommandPaletteIcon.backgroundJobs,
        keywords: const ['jobs', 'tasks', 'background', 'houtai', 'renwu', 'htrw'],
        priority: 50,
        requiredCapability: CommandCapabilityFlag.backgroundJobs,
        onExecute: callbacks.onOpenBackgroundJobs,
      ),
      CommandPaletteItem(
        id: 'feature:schedules',
        title: '定时任务',
        subtitle: '管理周期计划与自动化触发',
        section: CommandPaletteSection.featureCenters,
        icon: CommandPaletteIcon.scheduledTasks,
        keywords: const ['schedule', 'cron', 'timer', 'dingshi', 'renwu', 'dsrw'],
        priority: 48,
        requiredCapability: CommandCapabilityFlag.scheduledTasks,
        onExecute: callbacks.onOpenScheduledTasks,
      ),
      CommandPaletteItem(
        id: 'feature:subagents',
        title: '协作子代理',
        subtitle: '查看并切换并行协作子代理',
        section: CommandPaletteSection.featureCenters,
        icon: CommandPaletteIcon.subagents,
        keywords: const [
          'subagent',
          'agent',
          'worker',
          'xiezuo',
          'zidaili',
          'zdl',
        ],
        priority: 46,
        requiredCapability: CommandCapabilityFlag.subagents,
        onExecute: callbacks.onOpenSubagents,
      ),
      CommandPaletteItem(
        id: 'feature:plugins',
        title: '插件中心',
        subtitle: '管理已安装扩展与扩展市场',
        section: CommandPaletteSection.featureCenters,
        icon: CommandPaletteIcon.plugins,
        keywords: const ['plugin', 'extension', 'market', 'chajian', 'cj'],
        priority: 44,
        requiredCapability: CommandCapabilityFlag.plugins,
        onExecute: callbacks.onOpenPlugins,
      ),
      CommandPaletteItem(
        id: 'feature:presets',
        title: '预设管理',
        subtitle: '切换、导入与编辑智能体预设',
        section: CommandPaletteSection.featureCenters,
        icon: CommandPaletteIcon.presets,
        keywords: const ['preset', 'persona', 'profile', 'yushe', 'ys'],
        priority: 42,
        requiredCapability: CommandCapabilityFlag.presets,
        onExecute: callbacks.onOpenPresets,
      ),
    ]);

    return result;
  }

  static CommandPaletteIcon _classifyFileIcon(String filename) {
    final lower = filename.toLowerCase();
    const codeExts = [
      '.dart',
      '.ts',
      '.tsx',
      '.js',
      '.jsx',
      '.mjs',
      '.py',
      '.rs',
      '.go',
      '.swift',
      '.kt',
      '.java',
      '.c',
      '.cpp',
      '.h',
      '.sh',
      '.yaml',
      '.yml',
      '.json',
      '.toml',
      '.xml',
      '.css',
      '.html',
      '.sql',
    ];
    for (final ext in codeExts) {
      if (lower.endsWith(ext)) return CommandPaletteIcon.fileCode;
    }
    const docExts = ['.md', '.txt', '.rst', '.pdf', '.csv', '.log'];
    for (final ext in docExts) {
      if (lower.endsWith(ext)) return CommandPaletteIcon.fileDocument;
    }
    return CommandPaletteIcon.fileGeneric;
  }

  /// Returns whether [item] is permitted under [capabilities].
  bool isItemAvailable(
    CommandPaletteItem item,
    CommandPaletteCapabilities capabilities,
  ) {
    if (capabilities.isTemporaryChat && item.blocksInTemporaryChat) {
      return false;
    }
    if (item.requiresActiveSession && !capabilities.hasActiveSession) {
      return false;
    }
    final req = item.requiredCapability;
    if (req != null && !capabilities.supports(req)) {
      return false;
    }
    return true;
  }

  /// Runs capability filtering, tab scoping, fuzzy scoring, and section grouping.
  List<CommandPaletteSectionGroup> query({
    String query = '',
    required CommandPaletteCapabilities capabilities,
    CommandPaletteFilterTab filterTab = CommandPaletteFilterTab.all,
    int emptyAllSectionLimit = 5,
    int maxPerSectionWhenSearching = 12,
  }) {
    final trimmed = query.trim();
    final isEmptyQuery = trimmed.isEmpty;

    final bySection = <CommandPaletteSection, List<CommandPaletteMatch>>{};

    for (final item in _items) {
      if (!filterTab.includesSection(item.section)) continue;
      if (!isItemAvailable(item, capabilities)) continue;

      final recencyBonus = _recencyBoostFor(item, capabilities);

      if (isEmptyQuery) {
        final baseScore = item.priority.toDouble() + recencyBonus;
        bySection.putIfAbsent(item.section, () => []).add(
              CommandPaletteMatch(
                item: item,
                score: baseScore,
              ),
            );
        continue;
      }

      final scored = _scoreItem(item, trimmed, recencyBonus);
      if (scored != null) {
        bySection.putIfAbsent(item.section, () => []).add(scored);
      }
    }

    final groups = <CommandPaletteSectionGroup>[];
    for (final section in CommandPaletteSection.values) {
      final list = bySection[section];
      if (list == null || list.isEmpty) continue;

      list.sort((a, b) {
        final scoreCmp = b.score.compareTo(a.score);
        if (scoreCmp != 0) return scoreCmp;
        final prioCmp = b.item.priority.compareTo(a.item.priority);
        if (prioCmp != 0) return prioCmp;
        final tsCmp = (b.item.timestampMs ?? 0).compareTo(a.item.timestampMs ?? 0);
        if (tsCmp != 0) return tsCmp;
        return a.item.title.compareTo(b.item.title);
      });

      final int limit;
      if (isEmptyQuery) {
        if (filterTab == CommandPaletteFilterTab.all) {
          limit = section == CommandPaletteSection.quickActions
              ? 8
              : emptyAllSectionLimit;
        } else {
          limit = 40;
        }
      } else {
        limit = maxPerSectionWhenSearching;
      }

      final trimmedList =
          list.length > limit ? list.sublist(0, limit) : list;
      groups.add(
        CommandPaletteSectionGroup(
          section: section,
          matches: List<CommandPaletteMatch>.unmodifiable(trimmedList),
        ),
      );
    }

    return List<CommandPaletteSectionGroup>.unmodifiable(groups);
  }

  double _recencyBoostFor(
    CommandPaletteItem item,
    CommandPaletteCapabilities capabilities,
  ) {
    if (capabilities.isTemporaryChat || item.isEphemeral) return 0.0;
    final idx = _recentCommandIds.indexOf(item.id);
    if (idx < 0) return 0.0;
    return math.max(2.0, 22.0 - idx * 2.5);
  }

  CommandPaletteMatch? _scoreItem(
    CommandPaletteItem item,
    String query,
    double recencyBonus,
  ) {
    final titleHit = CommandPaletteFuzzyMatcher.matchText(item.title, query);
    final subtitleHit = item.subtitle != null && item.subtitle!.isNotEmpty
        ? CommandPaletteFuzzyMatcher.matchText(item.subtitle!, query)
        : null;

    double bestKeywordScore = -1.0;
    for (final kw in item.keywords) {
      final kwHit = CommandPaletteFuzzyMatcher.matchText(kw, query);
      if (kwHit != null && kwHit.score > bestKeywordScore) {
        bestKeywordScore = kwHit.score;
      }
    }

    // Combined multi-token fallback across "title subtitle" (e.g. "lib sheet")
    double combinedScore = -1.0;
    if (titleHit == null &&
        subtitleHit == null &&
        bestKeywordScore < 0 &&
        item.subtitle != null &&
        item.subtitle!.isNotEmpty) {
      final combinedHit = CommandPaletteFuzzyMatcher.matchText(
        '${item.title} ${item.subtitle!}',
        query,
      );
      if (combinedHit != null) {
        combinedScore = combinedHit.score * 0.65;
      }
    }

    if (titleHit == null &&
        subtitleHit == null &&
        bestKeywordScore < 0 &&
        combinedScore < 0) {
      return null;
    }

    var score = 0.0;
    if (titleHit != null) {
      score = math.max(score, titleHit.score * 1.18);
    }
    if (subtitleHit != null) {
      score = math.max(score, subtitleHit.score * 0.90);
    }
    if (bestKeywordScore > 0) {
      score = math.max(score, bestKeywordScore * 0.78);
    }
    if (combinedScore > 0) {
      score = math.max(score, combinedScore);
    }

    // Gentle section & priority tie-break + non-ephemeral recency boost
    final sectionBias = switch (item.section) {
      CommandPaletteSection.quickActions => 6.0,
      CommandPaletteSection.recentSessions => 4.0,
      CommandPaletteSection.workspaceFiles => 3.0,
      CommandPaletteSection.featureCenters => 2.0,
    };

    return CommandPaletteMatch(
      item: item,
      score: score + sectionBias + item.priority * 0.05 + recencyBonus * 0.3,
      titleHighlights: titleHit?.highlights ?? const [],
      subtitleHighlights: subtitleHit?.highlights ?? const [],
    );
  }
}
