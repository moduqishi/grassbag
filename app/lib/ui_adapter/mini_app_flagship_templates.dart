import 'dart:convert';
import 'dart:ui' show Color;

import 'mini_app_theme.dart';
import 'ui_protocol.dart';

/// Curated catalog metadata for each official flagship Mini-App showcase.
class GbFlagshipMiniAppMeta {
  const GbFlagshipMiniAppMeta({
    required this.id,
    required this.presetLabel,
    required this.tagline,
    required this.highlights,
  });

  final String id;
  final String presetLabel;
  final String tagline;
  final List<String> highlights;
}

/// Metadata table for the 3 flagship standalone-app showcases rendered in the
/// Mini-Apps workshop.
const List<GbFlagshipMiniAppMeta> kFlagshipMiniAppMetas = <GbFlagshipMiniAppMeta>[
  GbFlagshipMiniAppMeta(
    id: 'calm-breath',
    presetLabel: '液态玻璃',
    tagline: '空间声景 · 呼吸节律 · 静心统计',
    highlights: <String>['悬浮水滴 TabBar', '音乐播放条', '0.95 景深 Sheet'],
  ),
  GbFlagshipMiniAppMeta(
    id: 'page-pick',
    presetLabel: '杂志暖纸',
    tagline: '人文书摘 · 导航详情 · 待读拖拽书单',
    highlights: <String>['暖纸排版', '拖拽排序', '悬浮操作条'],
  ),
  GbFlagshipMiniAppMeta(
    id: 'pulse-habits',
    presetLabel: '极简平面',
    tagline: '每日习惯打卡 · 弹性数字 · 三 Tab 冲刺',
    highlights: <String>['极简微边', '弹性数字', '拖拽排序'],
  ),
];

/// Returns flagship showcase metadata when [id] is one of the 3 official
/// flagship apps, or `null` otherwise.
GbFlagshipMiniAppMeta? flagshipMiniAppMetaForId(String id) {
  for (final meta in kFlagshipMiniAppMetas) {
    if (meta.id == id) return meta;
  }
  return null;
}

/// Returns `true` when [id] belongs to the official flagship showcase trio.
bool isFlagshipMiniAppId(String id) => flagshipMiniAppMetaForId(id) != null;

/// Looks up a flagship showcase package by [id].
GbMiniAppPackage? findFlagshipMiniAppById(String id) {
  for (final pkg in kFlagshipMiniApps) {
    if (pkg.id == id) return pkg;
  }
  return null;
}

String _encodeScriptJson(Map<String, dynamic> raw) =>
    const JsonEncoder.withIndent('  ').convert(raw);

// =============================================================================
// 1. 澄息（calm-breath · liquidGlass 液态玻璃独立 App）
// =============================================================================

const String _calmBreathDataTs = r'''export interface SoundscapeTrack {
  id: string;
  title: string;
  subtitle: string;
  scene: string;
  badge: string;
  icon: string;
  durationSec: number;
  durationLabel: string;
}

export interface BreathPattern {
  id: string;
  name: string;
  cadence: string;
  inhaleSec: number;
  holdSec: number;
  exhaleSec: number;
  pauseSec: number;
  summary: string;
}

export interface CalmSession {
  id: string;
  label: string;
  minutes: number;
  tag: string;
}

export interface CalmStatsState {
  totalMinutes: number;
  streakDays: number;
  sessions: CalmSession[];
}

export const SOUNDSCAPE_TRACKS: SoundscapeTrack[] = [
  {
    id: "pine-rain",
    title: "松林微雨",
    subtitle: "针叶林间细雨 · 空间双耳录音",
    scene: "空间声景 · 精选",
    badge: "立体声",
    icon: "cloud",
    durationSec: 900,
    durationLabel: "15:00",
  },
  {
    id: "tidal-shore",
    title: "海浪潮汐",
    subtitle: "慢频潮汐拍岸 · 晚间助眠白噪",
    scene: "空间声景 · 舒缓",
    badge: "无损",
    icon: "waveform",
    durationSec: 1200,
    durationLabel: "20:00",
  },
  {
    id: "hearth-night",
    title: "炉火夜读",
    subtitle: "柴火轻噼啪声 · 沉浸阅读氛围",
    scene: "空间声景 · 专注",
    badge: "环绕",
    icon: "flame",
    durationSec: 1500,
    durationLabel: "25:00",
  },
  {
    id: "alpine-dawn",
    title: "高山清晨",
    subtitle: "风过林谷与清脆晨鸟 · 唤醒专注",
    scene: "空间声景 · 焕活",
    badge: "空间",
    icon: "cloud.sun",
    durationSec: 600,
    durationLabel: "10:00",
  },
];

export const BREATH_PATTERNS: BreathPattern[] = [
  {
    id: "478",
    name: "4-7-8 放松呼吸",
    cadence: "吸 4s · 屏 7s · 呼 8s",
    inhaleSec: 4,
    holdSec: 7,
    exhaleSec: 8,
    pauseSec: 0,
    summary: "减慢心率与交感神经兴奋，适合午休小憩与睡前放松。",
  },
  {
    id: "box",
    name: "盒式专注呼吸",
    cadence: "吸 4s · 屏 4s · 呼 4s · 停 4s",
    inhaleSec: 4,
    holdSec: 4,
    exhaleSec: 4,
    pauseSec: 4,
    summary: "四段均等节拍重建注意力锚点，适合深度工作前收敛心神。",
  },
];

export const DEFAULT_CALM_STATS: CalmStatsState = {
  totalMinutes: 185,
  streakDays: 12,
  sessions: [
    { id: "seed-1", label: "松林微雨 · 专注声景", minutes: 20, tag: "今天" },
    { id: "seed-2", label: "4-7-8 放松呼吸", minutes: 10, tag: "昨天" },
    { id: "seed-3", label: "炉火夜读 · 晚间静心", minutes: 25, tag: "周四" },
  ],
};

export const WEEKLY_CALM_BARS = [
  { label: "一", value: 20 },
  { label: "二", value: 35 },
  { label: "三", value: 25 },
  { label: "四", value: 40 },
  { label: "五", value: 30 },
  { label: "六", value: 20 },
  { label: "日", value: 15 },
];

export function nextTrackIndex(current: number, delta: number, total: number): number {
  if (total <= 0) return 0;
  return (current + delta + total) % total;
}

export function cycleDurationSeconds(pattern: BreathPattern, rounds: number): number {
  const safeRounds = Math.max(1, Math.round(rounds));
  const perCycle = pattern.inhaleSec + pattern.holdSec + pattern.exhaleSec + pattern.pauseSec;
  return perCycle * safeRounds;
}

export function appendCalmMinutes(
  prev: CalmStatsState,
  minutes: number,
  label: string,
): CalmStatsState {
  const safeMinutes = Math.max(1, Math.round(minutes));
  const nextSessions: CalmSession[] = [
    {
      id: "session-" + String(Date.now()) + "-" + String(prev.sessions.length + 1),
      label,
      minutes: safeMinutes,
      tag: "刚刚",
    },
    ...prev.sessions,
  ].slice(0, 12);
  return {
    totalMinutes: prev.totalMinutes + safeMinutes,
    streakDays: prev.streakDays + (prev.sessions.length === 0 ? 1 : 0),
    sessions: nextSessions,
  };
}
''';

const String _calmBreathIndexTsx = r'''import {
  TabView,
  Tab,
  NavigationStack,
  VStack,
  HStack,
  Section,
  LabeledContent,
  Text,
  Button,
  Badge,
  Stepper,
  SegmentedControl,
  Toggle,
  Slider,
  Gauge,
  Chart,
  MediaCard,
  AudioPlayerBar,
  ToastBanner,
  AnimatedNumber,
  EmptyState,
  ErrorBoundary,
  AlertBanner,
  useState,
  useTheme,
  Storage,
  HapticFeedback,
} from "scripting";
import {
  SOUNDSCAPE_TRACKS,
  BREATH_PATTERNS,
  DEFAULT_CALM_STATS,
  WEEKLY_CALM_BARS,
  nextTrackIndex,
  cycleDurationSeconds,
  appendCalmMinutes,
} from "./data";

const CALM_STORAGE_KEY = "calm_breath_stats_v1";
const BREATH_PHASES = ["吸气 · 缓缓充盈胸腔", "屏息 · 保持静谧觉察", "呼气 · 释放肩颈张力"];

function loadCalmStats() {
  const saved = Storage.get(CALM_STORAGE_KEY);
  if (saved && typeof saved === "object" && typeof saved.totalMinutes === "number") {
    return {
      totalMinutes: Number(saved.totalMinutes) || DEFAULT_CALM_STATS.totalMinutes,
      streakDays: Number(saved.streakDays) || DEFAULT_CALM_STATS.streakDays,
      sessions: Array.isArray(saved.sessions) ? saved.sessions : DEFAULT_CALM_STATS.sessions,
    };
  }
  return DEFAULT_CALM_STATS;
}

export default function App() {
  const theme = useTheme();
  const [activeTab, setActiveTab] = useState<number>(0);
  const [trackIndex, setTrackIndex] = useState<number>(0);
  const [isPlaying, setIsPlaying] = useState<boolean>(false);
  const [elapsedSec, setElapsedSec] = useState<number>(210);
  const [spatialDepth, setSpatialDepth] = useState<number>(68);
  const [sleepFadeOut, setSleepFadeOut] = useState<boolean>(true);
  const [breathHaptics, setBreathHaptics] = useState<boolean>(true);
  const [toastMsg, setToastMsg] = useState<string>("");
  const [toastTone, setToastTone] = useState<string>("info");

  // Breathing tab state (preserved when switching across tabs)
  const [patternIdx, setPatternIdx] = useState<number>(0);
  const [rounds, setRounds] = useState<number>(4);
  const [breathSheetOpen, setBreathSheetOpen] = useState<boolean>(false);
  const [phaseIdx, setPhaseIdx] = useState<number>(0);
  const [doneRounds, setDoneRounds] = useState<number>(0);

  // Persisted mindfulness stats
  const [stats, setStats] = useState(() => loadCalmStats());

  const currentTrack = SOUNDSCAPE_TRACKS[trackIndex] || SOUNDSCAPE_TRACKS[0];
  const currentPattern = BREATH_PATTERNS[patternIdx] || BREATH_PATTERNS[0];
  const totalBreathSec = cycleDurationSeconds(currentPattern, rounds);
  const trackProgress =
    currentTrack.durationSec > 0
      ? Math.min(1, Math.max(0, elapsedSec / currentTrack.durationSec))
      : 0;

  const notify = (msg: string, tone: string = "info") => {
    setToastMsg(msg);
    setToastTone(tone);
  };

  const togglePlay = () => {
    const next = !isPlaying;
    setIsPlaying(next);
    HapticFeedback.selection();
    notify(
      next
        ? "正在播放「" + currentTrack.title + "」· 空间声景"
        : "已暂停「" + currentTrack.title + "」",
      next ? "success" : "info",
    );
  };

  const selectTrack = (idx: number) => {
    const safeIdx = nextTrackIndex(idx, 0, SOUNDSCAPE_TRACKS.length);
    const chosen = SOUNDSCAPE_TRACKS[safeIdx];
    setTrackIndex(safeIdx);
    setElapsedSec(Math.round(chosen.durationSec * 0.18));
    setIsPlaying(true);
    HapticFeedback.selection();
    notify("已切换声景「" + chosen.title + "」", "success");
  };

  const stepTrack = (delta: number) => {
    selectTrack(nextTrackIndex(trackIndex, delta, SOUNDSCAPE_TRACKS.length));
  };

  const recordMinutes = (minutes: number, label: string) => {
    const updated = appendCalmMinutes(stats, minutes, label);
    Storage.set(CALM_STORAGE_KEY, updated);
    setStats(updated);
    HapticFeedback.selection();
    notify("已记录 " + String(minutes) + " 分钟静心时长", "success");
  };

  const openBreathGuide = () => {
    setPhaseIdx(0);
    setDoneRounds(0);
    setBreathSheetOpen(true);
    HapticFeedback.selection();
  };

  const advanceBreathStep = () => {
    HapticFeedback.selection();
    if (phaseIdx < BREATH_PHASES.length - 1) {
      setPhaseIdx(phaseIdx + 1);
      return;
    }
    const nextRounds = doneRounds + 1;
    setDoneRounds(nextRounds);
    setPhaseIdx(0);
    if (nextRounds >= rounds) {
      const gained = Math.max(3, Math.round(totalBreathSec / 25));
      recordMinutes(gained, currentPattern.name);
      setBreathSheetOpen(false);
    }
  };

  const breathProgress =
    rounds > 0
      ? Math.min(
          100,
          Math.round(((doneRounds + (phaseIdx + 1) / BREATH_PHASES.length) / rounds) * 100),
        )
      : 0;

  return (
    <TabView
      selection={activeTab}
      onChanged={(idx) => setActiveTab(Number(idx) || 0)}
      sheet={{
        isPresented: breathSheetOpen,
        title: currentPattern.name,
        detents: ["medium", "large"],
        onDismiss: () => setBreathSheetOpen(false),
        content: (
          <VStack spacing={14}>
            <Text font="caption" style={{ color: theme.colors.textSecondary }}>
              {currentPattern.cadence} · 目标 {String(rounds)} 轮（约 {String(totalBreathSec)} 秒）
            </Text>
            <Gauge
              value={breathProgress}
              min={0}
              max={100}
              label={"第 " + String(Math.min(doneRounds + 1, rounds)) + "/" + String(rounds) + " 轮"}
            />
            <Section header="当前节律">
              <LabeledContent label="引导指令" value={BREATH_PHASES[phaseIdx]} />
              <LabeledContent label="已完成轮次" value={String(doneRounds) + " / " + String(rounds)} />
            </Section>
            <HStack spacing={10}>
              <Button
                title={doneRounds + 1 >= rounds && phaseIdx === BREATH_PHASES.length - 1 ? "完成并记录" : "下一节拍"}
                variant="primary"
                systemImage="sparkles"
                flex={1}
                action={advanceBreathStep}
              />
              <Button
                title="收起引导"
                variant="secondary"
                flex={1}
                action={() => setBreathSheetOpen(false)}
              />
            </HStack>
          </VStack>
        ),
      }}
    >
      <Tab title="声景" systemImage="music.note">
        <NavigationStack navigationTitle="澄息">
          <VStack spacing={14}>
            {toastMsg ? (
              <ToastBanner
                message={toastMsg}
                tone={toastTone}
                dismissible={true}
                onDismiss={() => setToastMsg("")}
              />
            ) : null}

            <MediaCard
              eyebrow={currentTrack.scene}
              title={currentTrack.title}
              subtitle={currentTrack.subtitle}
              badge={currentTrack.badge}
              duration={currentTrack.durationLabel}
              icon={currentTrack.icon}
              progress={trackProgress}
              playable={true}
              isPlaying={isPlaying}
              onPlay={togglePlay}
              onTap={togglePlay}
            />

            <AudioPlayerBar
              title={currentTrack.title}
              subtitle={isPlaying ? "空间声景 · 播放中" : "空间声景 · 已暂停"}
              icon={currentTrack.icon}
              isPlaying={isPlaying}
              currentSeconds={elapsedSec}
              durationSeconds={currentTrack.durationSec}
              onTogglePlay={togglePlay}
              onPrevious={() => stepTrack(-1)}
              onNext={() => stepTrack(1)}
              onSeek={(ratio) => {
                const nextSec = Math.round(
                  Math.max(0, Math.min(1, Number(ratio) || 0)) * currentTrack.durationSec,
                );
                setElapsedSec(nextSec);
              }}
            />

            <Section header="精选声景目录">
              {SOUNDSCAPE_TRACKS.map((track, idx) => {
                const active = idx === trackIndex;
                return (
                  <HStack
                    key={track.id}
                    spacing={10}
                    onTapGesture={() => selectTrack(idx)}
                  >
                    <VStack spacing={2} flex={1}>
                      <Text
                        font="headline"
                        lineLimit={1}
                        style={{
                          color: active ? theme.colors.accent : theme.colors.text,
                        }}
                      >
                        {track.title}
                      </Text>
                      <Text
                        font="caption"
                        lineLimit={1}
                        style={{ color: theme.colors.textSecondary }}
                      >
                        {track.subtitle}
                      </Text>
                    </VStack>
                    <Badge
                      label={active && isPlaying ? "播放中" : track.durationLabel}
                      tone={active ? "accent" : "neutral"}
                    />
                  </HStack>
                );
              })}
            </Section>

            <Section header="空间声场与助眠">
              <Slider
                label="空间环绕深度"
                unit="%"
                min={0}
                max={100}
                value={spatialDepth}
                onChanged={(v) => setSpatialDepth(Math.round(Number(v) || 0))}
              />
              <Toggle
                title="睡前渐弱淡出"
                subtitle="倒计时结束前 2 分钟自动柔和降噪"
                value={sleepFadeOut}
                onChanged={(v) => {
                  setSleepFadeOut(Boolean(v));
                  HapticFeedback.selection();
                }}
              />
            </Section>
          </VStack>
        </NavigationStack>
      </Tab>

      <Tab title="呼吸" systemImage="moon.stars">
        <NavigationStack navigationTitle="呼吸节律">
          <VStack spacing={14}>
            {toastMsg ? (
              <ToastBanner
                message={toastMsg}
                tone={toastTone}
                dismissible={true}
                onDismiss={() => setToastMsg("")}
              />
            ) : null}

            <SegmentedControl
              value={patternIdx}
              options={["4-7-8 放松", "盒式呼吸"]}
              onChanged={(val) => {
                setPatternIdx(Number(val) || 0);
                HapticFeedback.selection();
              }}
            />

            <Section header={currentPattern.name}>
              <Text font="subheadline" style={{ color: theme.colors.textSecondary }}>
                {currentPattern.summary}
              </Text>
              <LabeledContent label="吸气" value={String(currentPattern.inhaleSec) + " 秒"} />
              <LabeledContent label="屏息" value={String(currentPattern.holdSec) + " 秒"} />
              <LabeledContent label="呼气" value={String(currentPattern.exhaleSec) + " 秒"} />
              {currentPattern.pauseSec > 0 ? (
                <LabeledContent label="停顿" value={String(currentPattern.pauseSec) + " 秒"} />
              ) : null}
            </Section>

            <Section header="循环设定">
              <Stepper
                title={"练习轮次（" + String(rounds) + " 轮 · 约 " + String(totalBreathSec) + " 秒）"}
                value={rounds}
                min={2}
                max={8}
                onChanged={(v) => {
                  setRounds(Number(v) || 4);
                  HapticFeedback.selection();
                }}
              />
            </Section>

            <Button
              title="开始呼吸引导"
              variant="primary"
              systemImage="moon.stars"
              action={openBreathGuide}
            />

            <Section header="引导体验设定">
              <Toggle
                title="节拍轻触反馈"
                subtitle="每次吸气、屏息与呼气切换时轻振提示"
                value={breathHaptics}
                onChanged={(v) => {
                  setBreathHaptics(Boolean(v));
                  HapticFeedback.selection();
                }}
              />
              <LabeledContent label="推荐搭配声景" value={currentTrack.title} />
              <LabeledContent label="单轮呼吸耗时" value={String(Math.round(totalBreathSec / Math.max(1, rounds))) + " 秒"} />
            </Section>
          </VStack>
        </NavigationStack>
      </Tab>

      <Tab title="统计" systemImage="chart.bar">
        <NavigationStack navigationTitle="静心统计">
          <VStack spacing={14}>
            {toastMsg ? (
              <ToastBanner
                message={toastMsg}
                tone={toastTone}
                dismissible={true}
                onDismiss={() => setToastMsg("")}
              />
            ) : null}
            <HStack spacing={10}>
              <VStack
                spacing={4}
                flex={1}
                style={{
                  surfaceStyle: "liquidGlass",
                  borderRadius: 18,
                  padding: 14,
                }}
              >
                <Text font="caption" style={{ color: theme.colors.textSecondary }}>
                  本月静心
                </Text>
                <AnimatedNumber
                  value={stats.totalMinutes}
                  suffix=" 分钟"
                  decimals={0}
                  fontSize={26}
                />
                <Text font="caption2" style={{ color: theme.colors.textSecondary }}>
                  已同步至本地存储
                </Text>
              </VStack>
              <VStack
                spacing={4}
                flex={1}
                style={{
                  surfaceStyle: "liquidGlass",
                  borderRadius: 18,
                  padding: 14,
                }}
              >
                <Text font="caption" style={{ color: theme.colors.textSecondary }}>
                  连续天数
                </Text>
                <AnimatedNumber
                  value={stats.streakDays}
                  suffix=" 天"
                  decimals={0}
                  fontSize={26}
                />
                <Text font="caption2" style={{ color: theme.colors.textSecondary }}>
                  每日节律保持
                </Text>
              </VStack>
            </HStack>

            <ErrorBoundary fallback={() => <AlertBanner title="图表降级" message="暂无法渲染趋势图" tone="warn" />}>
              <Section header="本周静心分布（分钟）">
                <Chart type="bar" data={WEEKLY_CALM_BARS} />
              </Section>
            </ErrorBoundary>

            <Section header="快速记录静心">
              <HStack spacing={10}>
                <Button
                  title="记 10 分钟"
                  variant="primary"
                  flex={1}
                  action={() => recordMinutes(10, currentTrack.title + " · 静心")}
                />
                <Button
                  title="记 25 分钟"
                  variant="secondary"
                  flex={1}
                  action={() => recordMinutes(25, currentTrack.title + " · 深度专注")}
                />
              </HStack>
            </Section>

            {stats.sessions.length === 0 ? (
              <EmptyState
                icon="sparkles"
                title="暂无静心记录"
                subtitle="完成一次呼吸引导或点击上方快捷记录"
              />
            ) : (
              <Section header="近期静心记录">
                {stats.sessions.map((item) => (
                  <LabeledContent
                    key={item.id}
                    label={item.label}
                    value={String(item.minutes) + " 分钟 · " + item.tag}
                  />
                ))}
              </Section>
            )}
          </VStack>
        </NavigationStack>
      </Tab>
    </TabView>
  );
}

export function runTests() {
  const wrappedNext = nextTrackIndex(3, 1, SOUNDSCAPE_TRACKS.length);
  const wrappedPrev = nextTrackIndex(0, -1, SOUNDSCAPE_TRACKS.length);
  const dur478 = cycleDurationSeconds(BREATH_PATTERNS[0], 4);
  const durBox = cycleDurationSeconds(BREATH_PATTERNS[1], 3);
  const nextStats = appendCalmMinutes(DEFAULT_CALM_STATS, 15, "单元测试静心");
  const ok =
    wrappedNext === 0 &&
    wrappedPrev === 3 &&
    dur478 === 76 &&
    durBox === 48 &&
    nextStats.totalMinutes === DEFAULT_CALM_STATS.totalMinutes + 15 &&
    nextStats.sessions.length === DEFAULT_CALM_STATS.sessions.length + 1;
  return {
    ok,
    summary: ok
      ? "澄息核心逻辑通过：曲目循环、4-7-8/盒式呼吸时长与静心统计追加均准确"
      : "澄息核心逻辑断言失败",
  };
}
''';

// =============================================================================
// 2. 拾页（page-pick · editorial 杂志暖纸独立 App）
// =============================================================================

const String _pagePickDataTs = r'''export interface ReadingExcerpt {
  id: string;
  book: string;
  author: string;
  category: string;
  quote: string;
  note: string;
  pageLabel: string;
  starred: boolean;
}

export const PAGE_PICK_CATEGORIES: string[] = [
  "全部",
  "人文随笔",
  "设计美学",
  "科学思维",
  "诗意生活",
  "收藏夹",
  "待读清单",
];

export const DEFAULT_EXCERPTS: ReadingExcerpt[] = [
  {
    id: "ex-1",
    book: "设计中的设计",
    author: "原研哉",
    category: "设计美学",
    quote: "留白并非空无一物，而是让意义得以呼吸与生长的容器。",
    note: "克制的界面层次，恰如一本排版从容的纸质杂志。",
    pageLabel: "P.42 · 第二章",
    starred: true,
  },
  {
    id: "ex-2",
    book: "瓦尔登湖",
    author: "亨利·戴维·梭罗",
    category: "人文随笔",
    quote: "我步入丛林，因为我希望生活得有意义，吸取生命中所有的精髓。",
    note: "在喧嚣的数字信息流中，主动为深度阅读划出一片林间空地。",
    pageLabel: "P.108 · 我为何而活",
    starred: true,
  },
  {
    id: "ex-3",
    book: "万物皆数",
    author: "米卡埃尔·洛奈",
    category: "科学思维",
    quote: "真正优雅的秩序从不喧哗，它藏在比例、对称与反复推敲的细节里。",
    note: "好工具也是如此：把复杂度留在底层，把平静交还给使用者。",
    pageLabel: "P.164 · 几何之诗",
    starred: false,
  },
  {
    id: "ex-4",
    book: "日日是好日",
    author: "森下典子",
    category: "诗意生活",
    quote: "雨天听雨，雪天赏雪，夏天感受暑气，冬天体会刺骨寒风。",
    note: "把每一页读过的句子按心境排列，像整理四季的书签。",
    pageLabel: "P.89 · 十五种雨声",
    starred: false,
  },
];

export function filterExcerpts(
  items: ReadingExcerpt[],
  category: string,
  starredOnly: boolean,
): ReadingExcerpt[] {
  return items.filter((item) => {
    if (starredOnly && !item.starred) return false;
    if (category === "全部") return true;
    if (category === "收藏夹") return item.starred;
    return item.category === category;
  });
}

export function reorderExcerpts(
  items: ReadingExcerpt[],
  fromIdx: number,
  toIdx: number,
): ReadingExcerpt[] {
  if (
    fromIdx < 0 ||
    toIdx < 0 ||
    fromIdx >= items.length ||
    toIdx >= items.length ||
    fromIdx === toIdx
  ) {
    return items;
  }
  const next = [...items];
  const moved = next.splice(fromIdx, 1)[0];
  next.splice(toIdx, 0, moved);
  return next;
}

export function createExcerptItem(
  quote: string,
  book: string,
  category: string,
): ReadingExcerpt | null {
  const cleanQuote = quote.trim();
  if (!cleanQuote) return null;
  const rawBook = book.trim() || "未命名手记";
  const parts = rawBook.split("·");
  const title = (parts[0] || rawBook).trim();
  const author = (parts[1] || "个人摘录").trim();
  return {
    id: "ex-" + String(Date.now()),
    book: title,
    author,
    category: category.trim() || "人文随笔",
    quote: cleanQuote,
    note: "收录于拾页暖纸书摘",
    pageLabel: "刚刚摘录",
    starred: false,
  };
}
''';

const String _pagePickIndexTsx = r'''import {
  NavigationStack,
  NavigationLink,
  ScrollView,
  VStack,
  HStack,
  Section,
  LabeledContent,
  Text,
  Button,
  Badge,
  TextField,
  Chip,
  Chips,
  ReorderableList,
  FloatingActionBar,
  EmptyState,
  ToastBanner,
  useState,
  useTheme,
  Storage,
  HapticFeedback,
} from "scripting";
import {
  PAGE_PICK_CATEGORIES,
  DEFAULT_EXCERPTS,
  filterExcerpts,
  reorderExcerpts,
  createExcerptItem,
} from "./data";

const PAGE_PICK_STORAGE_KEY = "page_pick_excerpts_v1";

function loadExcerpts() {
  const saved = Storage.get(PAGE_PICK_STORAGE_KEY);
  if (Array.isArray(saved) && saved.length > 0) {
    return saved;
  }
  return DEFAULT_EXCERPTS;
}

export default function App() {
  const theme = useTheme();
  const [excerpts, setExcerpts] = useState(() => loadExcerpts());
  const [category, setCategory] = useState<string>("全部");
  const [starredOnly, setStarredOnly] = useState<boolean>(false);
  const [composerOpen, setComposerOpen] = useState<boolean>(false);
  const [draftQuote, setDraftQuote] = useState<string>("");
  const [draftBook, setDraftBook] = useState<string>("");
  const [draftCategory, setDraftCategory] = useState<string>("人文随笔");
  const [toastMsg, setToastMsg] = useState<string>("");

  const visibleItems = filterExcerpts(excerpts, category, starredOnly);

  const persistExcerpts = (next: any[]) => {
    Storage.set(PAGE_PICK_STORAGE_KEY, next);
    setExcerpts(next);
  };

  const toggleStar = (id: string) => {
    const target = excerpts.find((item) => item.id === id);
    const next = excerpts.map((item) =>
      item.id === id ? { ...item, starred: !item.starred } : item,
    );
    persistExcerpts(next);
    HapticFeedback.selection();
    if (target) {
      setToastMsg(
        target.starred
          ? "已将《" + target.book + "》移出收藏夹"
          : "已收藏《" + target.book + "》书摘",
      );
    }
  };

  const handleReorder = (fromVisibleIdx: number, toVisibleIdx: number) => {
    const fromItem = visibleItems[fromVisibleIdx];
    const toItem = visibleItems[toVisibleIdx];
    if (!fromItem || !toItem) return;
    const realFrom = excerpts.findIndex((x) => x.id === fromItem.id);
    const realTo = excerpts.findIndex((x) => x.id === toItem.id);
    if (realFrom < 0 || realTo < 0) return;
    const next = reorderExcerpts(excerpts, realFrom, realTo);
    persistExcerpts(next);
    HapticFeedback.selection();
    setToastMsg("已更新书单顺序并保存");
  };

  const handleSaveExcerpt = () => {
    const created = createExcerptItem(draftQuote, draftBook, draftCategory);
    if (!created) {
      setToastMsg("请先输入一段书摘句子");
      return;
    }
    const next = [created, ...excerpts];
    persistExcerpts(next);
    setDraftQuote("");
    setDraftBook("");
    setCategory("全部");
    setStarredOnly(false);
    setComposerOpen(false);
    HapticFeedback.selection();
    setToastMsg("已收录书摘《" + created.book + "》");
  };

  const handleToggleFilter = () => {
    const next = !starredOnly;
    setStarredOnly(next);
    HapticFeedback.selection();
    setToastMsg(next ? "已开启「仅看收藏」筛选" : "已恢复显示全部书摘");
  };

  const renderDetailView = (item: any) => (
    <VStack spacing={16} padding={16}>
      <VStack spacing={8}>
        <Text font="caption" style={{ color: theme.colors.accent }}>
          {item.category} · {item.pageLabel}
        </Text>
        <Text font="title3" style={{ color: theme.colors.text, lineHeight: 30 }}>
          「{item.quote}」
        </Text>
        <Text font="subheadline" style={{ color: theme.colors.textSecondary }}>
          —— 《{item.book}》 · {item.author}
        </Text>
      </VStack>
      <Section header="批注与阅读线索">
        <LabeledContent label="出处" value={"《" + item.book + "》"} />
        <LabeledContent label="作者" value={item.author} />
        <LabeledContent label="页码" value={item.pageLabel} />
        <Text font="subheadline" style={{ color: theme.colors.textSecondary }}>
          {item.note}
        </Text>
      </Section>
      <Button
        title={item.starred ? "移出收藏夹" : "加入收藏夹"}
        variant="secondary"
        systemImage={item.starred ? "bookmark.fill" : "bookmark"}
        action={() => toggleStar(item.id)}
      />
    </VStack>
  );

  return (
    <NavigationStack
      navigationTitle="拾页"
      sheet={{
        isPresented: composerOpen,
        title: "记录新书摘",
        detents: ["medium", "large"],
        onDismiss: () => setComposerOpen(false),
        content: (
          <VStack spacing={14}>
            <TextField
              title="摘录句子"
              placeholder="输入打动你的一段文字..."
              value={draftQuote}
              onChanged={(text) => setDraftQuote(text)}
            />
            <TextField
              title="书名与作者"
              placeholder="例如：看不见的城市 · 卡尔维诺"
              value={draftBook}
              onChanged={(text) => setDraftBook(text)}
            />
            <VStack spacing={6}>
              <Text font="caption" style={{ color: theme.colors.textSecondary }}>
                书摘归类
              </Text>
              <Chips
                options={["人文随笔", "设计美学", "科学思维", "诗意生活"]}
                value={draftCategory}
                onChanged={(v) => setDraftCategory(String(v))}
              />
            </VStack>
            <Button
              title="收录书摘"
              variant="primary"
              systemImage="checkmark"
              action={handleSaveExcerpt}
            />
          </VStack>
        ),
      }}
    >
      <VStack spacing={14}>
        {toastMsg ? (
          <ToastBanner
            message={toastMsg}
            tone="info"
            dismissible={true}
            onDismiss={() => setToastMsg("")}
          />
        ) : null}

        <ScrollView axes="horizontal" spacing={8}>
          {PAGE_PICK_CATEGORIES.map((cat) => {
            const active = category === cat;
            return (
              <Chip
                key={cat}
                label={cat}
                selected={active}
                onTap={() => {
                  setCategory(cat);
                  HapticFeedback.selection();
                }}
              />
            );
          })}
        </ScrollView>

        <HStack spacing={8}>
          <Text font="caption" style={{ color: theme.colors.textSecondary }} flex={1}>
            {starredOnly
              ? "已筛选收藏书摘 · 长按右侧手柄可拖拽排序"
              : "共收录 " + String(visibleItems.length) + " 页书摘 · 点击进入正文，拖拽调整书单顺序"}
          </Text>
          {starredOnly ? <Badge label="仅收藏" tone="accent" /> : null}
        </HStack>

        {visibleItems.length === 0 ? (
          <EmptyState
            icon="book"
            title="此处尚且留白"
            subtitle="当前分类下还没有书摘，试试切换分类或记下一句新的摘录"
            actionLabel="记录书摘"
            action={() => setComposerOpen(true)}
            secondaryActionLabel="查看全部"
            onSecondaryAction={() => {
              setCategory("全部");
              setStarredOnly(false);
            }}
          />
        ) : (
          <ReorderableList onReorder={handleReorder}>
            {visibleItems.map((item) => (
              <NavigationLink
                key={item.id}
                buttonStyle="plain"
                destination={renderDetailView(item)}
                label={
                  <VStack spacing={6}>
                    <HStack spacing={6}>
                      <Text font="caption" style={{ color: theme.colors.accent }} flex={1}>
                        {item.category} · {item.pageLabel}
                      </Text>
                      {item.starred ? <Badge label="已收藏" tone="accent" /> : null}
                    </HStack>
                    <Text
                      font="body"
                      lineLimit={2}
                      style={{ color: theme.colors.text, lineHeight: 22 }}
                    >
                      「{item.quote}」
                    </Text>
                    <Text
                      font="caption"
                      lineLimit={1}
                      style={{ color: theme.colors.textSecondary }}
                    >
                      《{item.book}》 · {item.author}
                    </Text>
                  </VStack>
                }
              >
                {"《" + item.book + "》"}
              </NavigationLink>
            ))}
          </ReorderableList>
        )}

        <FloatingActionBar
          leadingText={String(excerpts.length) + " 页馆藏"}
          secondaryLabel={starredOnly ? "全部" : "筛选"}
          secondaryIcon="line.3.horizontal.decrease.circle"
          onSecondary={handleToggleFilter}
          primaryLabel="记录书摘"
          primaryIcon="plus"
          onPrimary={() => {
            HapticFeedback.selection();
            setComposerOpen(true);
          }}
        />
      </VStack>
    </NavigationStack>
  );
}

export function runTests() {
  const onlyDesign = filterExcerpts(DEFAULT_EXCERPTS, "设计美学", false);
  const emptyWishlist = filterExcerpts(DEFAULT_EXCERPTS, "待读清单", false);
  const moved = reorderExcerpts(DEFAULT_EXCERPTS, 0, 2);
  const created = createExcerptItem("光穿过页边。", "雪国 · 川端康成", "诗意生活");
  const rejected = createExcerptItem("   ", "空白", "人文随笔");
  const ok =
    onlyDesign.length === 1 &&
    emptyWishlist.length === 0 &&
    moved[2].id === DEFAULT_EXCERPTS[0].id &&
    created !== null &&
    created.book === "雪国" &&
    created.author === "川端康成" &&
    rejected === null;
  return {
    ok,
    summary: ok
      ? "拾页核心逻辑通过：分类筛选、空态命中、书单重排与书摘解析均准确"
      : "拾页核心逻辑断言失败",
  };
}
''';

// =============================================================================
// 3. 脉搏（pulse-habits · minimalFlat 极简平面独立 App）
// =============================================================================

const String _pulseHabitsDataTs = r'''export interface PulseHabit {
  id: string;
  title: string;
  target: string;
  tag: string;
  done: boolean;
  streak: number;
}

export const DEFAULT_PULSE_HABITS: PulseHabit[] = [
  {
    id: "hb-1",
    title: "晨间核心拉伸",
    target: "12 分钟 · 唤醒脊柱",
    tag: "体能",
    done: true,
    streak: 14,
  },
  {
    id: "hb-2",
    title: "深度专注冲刺",
    target: "50 分钟 · 零打断",
    tag: "专注",
    done: true,
    streak: 9,
  },
  {
    id: "hb-3",
    title: "专业精读 20 页",
    target: "20 页 · 输出 3 条笔记",
    tag: "阅读",
    done: false,
    streak: 18,
  },
  {
    id: "hb-4",
    title: "23:00 前熄屏",
    target: "睡眠节律对齐",
    tag: "作息",
    done: false,
    streak: 6,
  },
];

export const WEEKLY_PULSE_BARS = [
  { label: "一", value: 75 },
  { label: "二", value: 100 },
  { label: "三", value: 75 },
  { label: "四", value: 50 },
  { label: "五", value: 100 },
  { label: "六", value: 75 },
  { label: "日", value: 50 },
];

export function computeCompletionRate(habits: PulseHabit[]): number {
  if (habits.length === 0) return 0;
  const doneCount = habits.filter((h) => h.done).length;
  return Math.round((doneCount / habits.length) * 100);
}

export function computeLongestStreak(habits: PulseHabit[]): number {
  if (habits.length === 0) return 0;
  let best = 0;
  for (const h of habits) {
    if (h.streak > best) best = h.streak;
  }
  return best;
}

export function toggleHabitById(habits: PulseHabit[], id: string): PulseHabit[] {
  return habits.map((h) => {
    if (h.id !== id) return h;
    const nextDone = !h.done;
    return {
      ...h,
      done: nextDone,
      streak: nextDone ? h.streak + 1 : Math.max(0, h.streak - 1),
    };
  });
}

export function reorderHabitsList(
  habits: PulseHabit[],
  fromIdx: number,
  toIdx: number,
): PulseHabit[] {
  if (
    fromIdx < 0 ||
    toIdx < 0 ||
    fromIdx >= habits.length ||
    toIdx >= habits.length ||
    fromIdx === toIdx
  ) {
    return habits;
  }
  const next = [...habits];
  const moved = next.splice(fromIdx, 1)[0];
  next.splice(toIdx, 0, moved);
  return next;
}

export const PULSE_HABIT_TAGS: string[] = ["全部", "专注", "体能", "阅读", "作息"];

export function filterHabitsByTag(habits: PulseHabit[], tag: string): PulseHabit[] {
  if (!tag || tag === "全部") return habits;
  return habits.filter((h) => h.tag === tag);
}

export function createHabitItem(
  title: string,
  target: string,
  tag: string,
): PulseHabit | null {
  const cleanTitle = title.trim();
  if (!cleanTitle) return null;
  return {
    id: "hb-" + String(Date.now()),
    title: cleanTitle,
    target: target.trim() || "每日 1 次",
    tag: tag.trim() || "专注",
    done: false,
    streak: 1,
  };
}
''';

const String _pulseHabitsIndexTsx = r'''import {
  TabView,
  Tab,
  NavigationStack,
  ScrollView,
  VStack,
  HStack,
  Section,
  LabeledContent,
  Text,
  Button,
  Badge,
  TextField,
  Chip,
  Chips,
  ProgressView,
  Chart,
  AnimatedNumber,
  ReorderableList,
  FloatingActionBar,
  ToastBanner,
  EmptyState,
  ErrorBoundary,
  AlertBanner,
  useState,
  useTheme,
  Storage,
  HapticFeedback,
} from "scripting";
import {
  DEFAULT_PULSE_HABITS,
  PULSE_HABIT_TAGS,
  WEEKLY_PULSE_BARS,
  computeCompletionRate,
  computeLongestStreak,
  filterHabitsByTag,
  toggleHabitById,
  reorderHabitsList,
  createHabitItem,
} from "./data";

const PULSE_STORAGE_KEY = "pulse_habits_v1";

function loadHabits() {
  const saved = Storage.get(PULSE_STORAGE_KEY);
  if (Array.isArray(saved) && saved.length > 0) {
    return saved;
  }
  return DEFAULT_PULSE_HABITS;
}

export default function App() {
  const theme = useTheme();
  const [activeTab, setActiveTab] = useState<number>(0);
  const [habits, setHabits] = useState(() => loadHabits());
  const [selectedTag, setSelectedTag] = useState<string>("全部");
  const [undoSnapshot, setUndoSnapshot] = useState<any[] | null>(null);
  const [toastMsg, setToastMsg] = useState<string>("");
  const [toastTone, setToastTone] = useState<string>("success");
  const [addSheetOpen, setAddSheetOpen] = useState<boolean>(false);
  const [draftName, setDraftName] = useState<string>("");
  const [draftTarget, setDraftTarget] = useState<string>("");
  const [draftTag, setDraftTag] = useState<string>("专注");

  const completionRate = computeCompletionRate(habits);
  const longestStreak = computeLongestStreak(habits);
  const doneCount = habits.filter((h) => h.done).length;
  const visibleChecklist = filterHabitsByTag(habits, selectedTag);

  const persistHabits = (next: any[]) => {
    Storage.set(PULSE_STORAGE_KEY, next);
    setHabits(next);
  };

  const handleToggleHabit = (habit: any) => {
    setUndoSnapshot(habits);
    const next = toggleHabitById(habits, habit.id);
    persistHabits(next);
    HapticFeedback.selection();
    const nowDone = !habit.done;
    setToastTone(nowDone ? "success" : "info");
    setToastMsg(
      nowDone
        ? "已完成打卡「" + habit.title + "」"
        : "已取消打卡「" + habit.title + "」",
    );
  };

  const handleUndo = () => {
    if (!undoSnapshot) return;
    persistHabits(undoSnapshot);
    setUndoSnapshot(null);
    setToastMsg("");
    HapticFeedback.selection();
  };

  const handleReorder = (fromVisibleIdx: number, toVisibleIdx: number) => {
    const fromItem = visibleChecklist[fromVisibleIdx];
    const toItem = visibleChecklist[toVisibleIdx];
    if (!fromItem || !toItem) return;
    const realFrom = habits.findIndex((h) => h.id === fromItem.id);
    const realTo = habits.findIndex((h) => h.id === toItem.id);
    if (realFrom < 0 || realTo < 0) return;
    const next = reorderHabitsList(habits, realFrom, realTo);
    persistHabits(next);
    setUndoSnapshot(null);
    setToastTone("info");
    setToastMsg("已调整习惯执行顺序并保存");
    HapticFeedback.selection();
  };

  const handleCreateHabit = () => {
    const created = createHabitItem(draftName, draftTarget, draftTag);
    if (!created) {
      setToastTone("warn");
      setToastMsg("请输入习惯名称");
      return;
    }
    const next = [created, ...habits];
    persistHabits(next);
    setDraftName("");
    setDraftTarget("");
    setSelectedTag("全部");
    setAddSheetOpen(false);
    setUndoSnapshot(null);
    setToastTone("success");
    setToastMsg("已新增习惯「" + created.title + "」");
    HapticFeedback.selection();
  };

  const renderToast = () =>
    toastMsg ? (
      <ToastBanner
        message={toastMsg}
        tone={toastTone}
        actionLabel={undoSnapshot ? "撤销" : undefined}
        onAction={undoSnapshot ? handleUndo : undefined}
        dismissible={true}
        onDismiss={() => {
          setToastMsg("");
          setUndoSnapshot(null);
        }}
      />
    ) : null;

  return (
    <TabView
      selection={activeTab}
      onChanged={(idx) => setActiveTab(Number(idx) || 0)}
      sheet={{
        isPresented: addSheetOpen,
        title: "新建习惯",
        detents: ["medium", "large"],
        onDismiss: () => setAddSheetOpen(false),
        content: (
          <VStack spacing={14}>
            <TextField
              title="习惯名称"
              placeholder="例如：晚间复盘 15 分钟"
              value={draftName}
              onChanged={(v) => setDraftName(v)}
            />
            <TextField
              title="每日目标"
              placeholder="例如：15 分钟 / 500 字"
              value={draftTarget}
              onChanged={(v) => setDraftTarget(v)}
            />
            <VStack spacing={6}>
              <Text font="caption" style={{ color: theme.colors.textSecondary }}>
                习惯领域
              </Text>
              <Chips
                options={["专注", "体能", "阅读", "作息"]}
                value={draftTag}
                onChanged={(v) => setDraftTag(String(v))}
              />
            </VStack>
            <Button
              title="创建习惯"
              variant="primary"
              systemImage="plus"
              action={handleCreateHabit}
            />
          </VStack>
        ),
      }}
    >
      <Tab title="今日" systemImage="checkmark.circle">
        <NavigationStack navigationTitle="脉搏">
          <VStack spacing={14}>
            {renderToast()}

            <HStack spacing={10}>
              <VStack
                spacing={4}
                flex={1}
                style={{
                  surfaceStyle: "outlined",
                  borderRadius: 14,
                  padding: 14,
                }}
              >
                <Text font="caption" style={{ color: theme.colors.textSecondary }}>
                  今日完成率
                </Text>
                <AnimatedNumber
                  value={completionRate}
                  suffix="%"
                  decimals={0}
                  fontSize={28}
                />
                <Text font="caption2" style={{ color: theme.colors.textSecondary }}>
                  已完成 {String(doneCount)} / {String(habits.length)} 项
                </Text>
              </VStack>
              <VStack
                spacing={4}
                flex={1}
                style={{
                  surfaceStyle: "outlined",
                  borderRadius: 14,
                  padding: 14,
                }}
              >
                <Text font="caption" style={{ color: theme.colors.textSecondary }}>
                  最长连胜
                </Text>
                <AnimatedNumber
                  value={longestStreak}
                  suffix=" 天"
                  decimals={0}
                  fontSize={28}
                />
                <Text font="caption2" style={{ color: theme.colors.textSecondary }}>
                  建筑级每日节拍
                </Text>
              </VStack>
            </HStack>

            {habits.length === 0 ? (
              <EmptyState
                icon="checkmark.circle"
                title="暂无习惯清单"
                subtitle="添加一个每日微习惯，开启连续冲刺"
                actionLabel="新建习惯"
                action={() => setAddSheetOpen(true)}
              />
            ) : (
              <Section header="今日冲刺打卡">
                {habits.map((habit) => (
                  <HStack key={habit.id} spacing={10}>
                    <VStack spacing={3} flex={1}>
                      <HStack spacing={6}>
                        <Text
                          font="headline"
                          lineLimit={1}
                          style={{ color: theme.colors.text }}
                        >
                          {habit.title}
                        </Text>
                        <Badge
                          label={String(habit.streak) + " 天"}
                          tone={habit.done ? "ok" : "neutral"}
                        />
                      </HStack>
                      <Text
                        font="caption"
                        lineLimit={1}
                        style={{ color: theme.colors.textSecondary }}
                      >
                        {habit.tag} · {habit.target}
                      </Text>
                    </VStack>
                    <Button
                      title={habit.done ? "已完成" : "打卡"}
                      variant="secondary"
                      systemImage={habit.done ? "checkmark.circle.fill" : "circle"}
                      frame={{ width: 96 }}
                      action={() => handleToggleHabit(habit)}
                    />
                  </HStack>
                ))}
              </Section>
            )}

            <FloatingActionBar
              leadingText={"达成 " + String(completionRate) + "%"}
              primaryLabel="新增习惯"
              primaryIcon="plus"
              onPrimary={() => {
                HapticFeedback.selection();
                setAddSheetOpen(true);
              }}
            />

            <Section header="连胜能量条">
              {habits.map((habit) => (
                <VStack key={"today-bar-" + habit.id} spacing={5}>
                  <LabeledContent
                    label={habit.title}
                    value={String(habit.streak) + " 天连胜"}
                  />
                  <ProgressView value={Math.min(1, habit.streak / 21)} />
                </VStack>
              ))}
            </Section>
          </VStack>
        </NavigationStack>
      </Tab>

      <Tab title="趋势" systemImage="chart.bar">
        <NavigationStack navigationTitle="冲刺趋势">
          <VStack spacing={14}>
            <ErrorBoundary fallback={() => <AlertBanner title="图表降级" message="周期图表暂不可用" tone="warn" />}>
              <Section header="近 7 日完成率（%）">
                <Chart type="bar" data={WEEKLY_PULSE_BARS} />
              </Section>
            </ErrorBoundary>

            <Section header="习惯连胜进度">
              {habits.map((habit) => (
                <VStack key={habit.id} spacing={6}>
                  <LabeledContent
                    label={habit.title}
                    value={"连胜 " + String(habit.streak) + " 天 · " + (habit.done ? "今日已达" : "待打卡")}
                  />
                  <ProgressView value={Math.min(1, habit.streak / 21)} />
                </VStack>
              ))}
            </Section>

            <Section header="冲刺摘要">
              <LabeledContent label="活跃习惯" value={String(habits.length) + " 项"} />
              <LabeledContent label="今日达成" value={String(completionRate) + "%"} />
              <LabeledContent label="最长连胜" value={String(longestStreak) + " 天"} />
            </Section>
          </VStack>
        </NavigationStack>
      </Tab>

      <Tab title="清单" systemImage="list.bullet">
        <NavigationStack navigationTitle="习惯清单">
          <VStack spacing={14}>
            {renderToast()}

            <ScrollView axes="horizontal" spacing={8}>
              {PULSE_HABIT_TAGS.map((tag) => {
                const active = selectedTag === tag;
                return (
                  <Chip
                    key={tag}
                    label={tag}
                    selected={active}
                    onTap={() => {
                      setSelectedTag(tag);
                      HapticFeedback.selection();
                    }}
                  />
                );
              })}
            </ScrollView>

            <Text font="caption" style={{ color: theme.colors.textSecondary }}>
              共 {String(visibleChecklist.length)} 项习惯 · 拖动右侧手柄调整每日执行优先级
            </Text>

            {visibleChecklist.length === 0 ? (
              <EmptyState
                icon="list.bullet"
                title="该领域暂无习惯"
                subtitle="切换全部领域或创建一个新的每日微习惯"
                actionLabel="新建习惯"
                action={() => setAddSheetOpen(true)}
                secondaryActionLabel="查看全部"
                onSecondaryAction={() => setSelectedTag("全部")}
              />
            ) : (
              <ReorderableList onReorder={handleReorder}>
                {visibleChecklist.map((habit) => (
                  <HStack key={habit.id} spacing={8}>
                    <VStack spacing={3} flex={1}>
                      <HStack spacing={6}>
                        <Text
                          font="headline"
                          lineLimit={1}
                          style={{ color: theme.colors.text }}
                        >
                          {habit.title}
                        </Text>
                        <Badge
                          label={habit.tag}
                          tone={habit.done ? "ok" : "neutral"}
                        />
                      </HStack>
                      <Text
                        font="caption"
                        lineLimit={1}
                        style={{ color: theme.colors.textSecondary }}
                      >
                        {habit.target} · 连胜 {String(habit.streak)} 天
                      </Text>
                    </VStack>
                    <Button
                      title={habit.done ? "已达" : "打卡"}
                      variant="secondary"
                      systemImage={habit.done ? "checkmark.circle.fill" : "circle"}
                      frame={{ width: 86 }}
                      action={() => handleToggleHabit(habit)}
                    />
                  </HStack>
                ))}
              </ReorderableList>
            )}

            <FloatingActionBar
              leadingText={"共 " + String(habits.length) + " 项习惯"}
              primaryLabel="新增习惯"
              primaryIcon="plus"
              onPrimary={() => {
                HapticFeedback.selection();
                setAddSheetOpen(true);
              }}
            />
          </VStack>
        </NavigationStack>
      </Tab>
    </TabView>
  );
}

export function runTests() {
  const initialRate = computeCompletionRate(DEFAULT_PULSE_HABITS);
  const toggled = toggleHabitById(DEFAULT_PULSE_HABITS, "hb-3");
  const nextRate = computeCompletionRate(toggled);
  const nextStreak = computeLongestStreak(toggled);
  const reordered = reorderHabitsList(DEFAULT_PULSE_HABITS, 0, 3);
  const focusOnly = filterHabitsByTag(DEFAULT_PULSE_HABITS, "专注");
  const added = createHabitItem("每日冥想", "10 分钟", "专注");
  const ok =
    initialRate === 50 &&
    nextRate === 75 &&
    nextStreak === 19 &&
    reordered[3].id === "hb-1" &&
    focusOnly.length === 1 &&
    added !== null &&
    added.title === "每日冥想";
  return {
    ok,
    summary: ok
      ? "脉搏核心逻辑通过：完成率计算、打卡连胜递增、标签筛选、拖拽重排与新建习惯均准确"
      : "脉搏核心逻辑断言失败",
  };
}
''';

/// The 3 official flagship standalone-App showcase Mini-Apps (Phase 3 M3-D):
/// 1. 澄息 (`calm-breath`) — `liquidGlass`
/// 2. 拾页 (`page-pick`) — `editorial`
/// 3. 脉搏 (`pulse-habits`) — `minimalFlat`
final List<GbMiniAppPackage> kFlagshipMiniApps = <GbMiniAppPackage>[
  GbMiniAppPackage(
    id: 'calm-breath',
    name: '澄息',
    subtitle: '空间声景、呼吸节律引导与本地静心统计',
    icon: 'moon.stars',
    accent: 'blue',
    version: '1.0.0',
    author: 'GrassBag 官方精选',
    builtIn: true,
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    entryFile: 'index.tsx',
    permissions: const <String>['storage', 'haptics'],
    theme: const MiniAppThemeConfig(
      preset: MiniAppThemePreset.liquidGlass,
      surfaceStyle: MiniAppSurfaceStyle.liquidGlass,
      colorScheme: MiniAppColorSchemePreference.system,
      accentColor: '#0A84FF',
      glassBlur: 20.0,
      glassOpacity: 0.72,
      radiusScale: 1.0,
      allowUserOverride: true,
      background: MiniAppBackgroundConfig(
        type: MiniAppBackgroundType.ambientGradient,
        dark: MiniAppBackgroundTone(
          top: Color(0xFF14243B),
          bottom: Color(0xFF0E1728),
          glow: Color(0x664DA6E8),
          glowSecondary: Color(0x525F74E6),
        ),
        light: MiniAppBackgroundTone(
          top: Color(0xFFEAF3FC),
          bottom: Color(0xFFE3EEF9),
          glow: Color(0x887ABCF2),
          glowSecondary: Color(0x709BB5F4),
        ),
      ),
    ),
    files: <String, String>{
      'script.json': _encodeScriptJson(const <String, dynamic>{
        'id': 'calm-breath',
        'name': '澄息',
        'description': '空间声景、呼吸节律引导与本地静心统计',
        'icon': 'moon.stars',
        'color': '#0A84FF',
        'version': '1.0.0',
        'entryFile': 'index.tsx',
        'permissions': <String>['storage', 'haptics'],
        'theme': <String, dynamic>{
          'preset': 'liquidGlass',
          'surfaceStyle': 'liquidGlass',
          'colorScheme': 'system',
          'accentColor': '#0A84FF',
          'glassBlur': 20,
          'glassOpacity': 0.76,
          'radiusScale': 1.0,
          'allowUserOverride': true,
        },
      }),
      'data.ts': _calmBreathDataTs,
      'index.tsx': _calmBreathIndexTsx,
    },
  ),
  GbMiniAppPackage(
    id: 'page-pick',
    name: '拾页',
    subtitle: '暖纸杂志风深度阅读书摘与可排序待读书单',
    icon: 'book',
    accent: 'amber',
    version: '1.0.0',
    author: 'GrassBag 官方精选',
    builtIn: true,
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    entryFile: 'index.tsx',
    permissions: const <String>['storage', 'haptics'],
    theme: const MiniAppThemeConfig(
      preset: MiniAppThemePreset.editorial,
      surfaceStyle: MiniAppSurfaceStyle.solid,
      colorScheme: MiniAppColorSchemePreference.system,
      accentColor: '#B85D3B',
      glassBlur: 0.0,
      glassOpacity: 1.0,
      radiusScale: 0.75,
      fontFamily: MiniAppFontFamily.editorial,
      allowUserOverride: true,
    ),
    files: <String, String>{
      'script.json': _encodeScriptJson(const <String, dynamic>{
        'id': 'page-pick',
        'name': '拾页',
        'description': '暖纸杂志风深度阅读书摘与可排序待读书单',
        'icon': 'book',
        'color': '#B85D3B',
        'version': '1.0.0',
        'entryFile': 'index.tsx',
        'permissions': <String>['storage', 'haptics'],
        'theme': <String, dynamic>{
          'preset': 'editorial',
          'surfaceStyle': 'solid',
          'colorScheme': 'system',
          'accentColor': '#B85D3B',
          'glassBlur': 0,
          'glassOpacity': 1.0,
          'radiusScale': 0.75,
          'fontFamily': 'editorial',
          'allowUserOverride': true,
        },
      }),
      'data.ts': _pagePickDataTs,
      'index.tsx': _pagePickIndexTsx,
    },
  ),
  GbMiniAppPackage(
    id: 'pulse-habits',
    name: '脉搏',
    subtitle: '建筑感极简平面每日习惯打卡与连胜冲刺',
    icon: 'bolt',
    accent: 'emerald',
    version: '1.0.0',
    author: 'GrassBag 官方精选',
    builtIn: true,
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    entryFile: 'index.tsx',
    permissions: const <String>['storage', 'haptics'],
    theme: const MiniAppThemeConfig(
      preset: MiniAppThemePreset.minimalFlat,
      surfaceStyle: MiniAppSurfaceStyle.outlined,
      colorScheme: MiniAppColorSchemePreference.system,
      accentColor: '#10B981',
      glassBlur: 0.0,
      glassOpacity: 0.96,
      radiusScale: 0.85,
      allowUserOverride: true,
    ),
    files: <String, String>{
      'script.json': _encodeScriptJson(const <String, dynamic>{
        'id': 'pulse-habits',
        'name': '脉搏',
        'description': '建筑感极简平面每日习惯打卡与连胜冲刺',
        'icon': 'bolt',
        'color': '#10B981',
        'version': '1.0.0',
        'entryFile': 'index.tsx',
        'permissions': <String>['storage', 'haptics'],
        'theme': <String, dynamic>{
          'preset': 'minimalFlat',
          'surfaceStyle': 'outlined',
          'colorScheme': 'system',
          'accentColor': '#10B981',
          'glassBlur': 0,
          'glassOpacity': 0.96,
          'radiusScale': 0.85,
          'allowUserOverride': true,
        },
      }),
      'data.ts': _pulseHabitsDataTs,
      'index.tsx': _pulseHabitsIndexTsx,
    },
  ),
];
