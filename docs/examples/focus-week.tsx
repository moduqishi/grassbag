// @name 专注周报
// @id grassbag.example.focus-week
// @description 调整今天的专注轮数，观察周报和目标进度。示例数据仅在本次运行中变化。
// @icon chart.bar.fill
// @color #187662
import {
  Navigation, NavigationStack, VStack, HStack, Text, Section, HeroCard,
  MetricGrid, MetricCard, Chart, BarMark, Gauge, Sparkline, Stepper, useState,
} from "scripting";

function FocusWeek() {
  const [today, setToday] = useState(4);
  const rounds = [2, 4, 3, 5, 6, 2, today];
  const labels = ["一", "二", "三", "四", "五", "六", "日"];
  const total = rounds.reduce((sum, count) => sum + count, 0);
  const goal = 30;
  const tint = "#14866D";

  return (
    <NavigationStack>
      <VStack spacing={14}>
        <HeroCard
          title="专注周报"
          subtitle="周一至周日  ·  每轮 25 分钟"
          icon="chart.bar.fill"
          badge="本周"
          tone="accent"
        />
        <MetricGrid columns={2}>
          <MetricCard label="专注时长" value={`${total * 25} 分钟`} tone="accent" />
          <MetricCard label="完成轮数" value={`${total} 轮`} tone="ok" />
        </MetricGrid>
        <Section>
          <Chart title="每日专注轮数" kind="bar" tint={tint}>
            {rounds.map((count, i) => <BarMark x={labels[i]} y={count} />)}
          </Chart>
        </Section>
        <Section>
          <HStack spacing={16}>
            <Gauge
              value={Math.min(total, goal)}
              min={0}
              max={goal}
              currentValueLabel={`${Math.round(total / goal * 100)}%`}
              color={tint}
            />
            <VStack spacing={6} flex={1}>
              <Text font="headline">每周目标 · 30 轮</Text>
              <Text font="subheadline" foregroundStyle="secondary">
                {total >= goal ? "本周目标已完成" : `再专注 ${goal - total} 轮就能达成`}
              </Text>
              <Sparkline values={rounds} color={tint} />
            </VStack>
          </HStack>
        </Section>
        <Section>
          <Stepper title="今天完成" value={today} min={0} max={12} unit=" 轮"
            onChanged={(value) => setToday(value)} />
        </Section>
      </VStack>
    </NavigationStack>
  );
}

Navigation.present(<FocusWeek />);
