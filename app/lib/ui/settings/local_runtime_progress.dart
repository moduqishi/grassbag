// Native percent values for A/B upgrades are internal stage markers, not bytes.
int? localCoreUpdateStep(String stage) => switch (stage) {
  'upgrade_prepare' => 1,
  'upgrade_npm' => 2,
  'upgrade_verify' => 3,
  'upgrade_switch' => 4,
  _ => null,
};

bool localContainerIsInitializing({
  required bool engineStarting,
  required String stage,
  required int progress,
}) =>
    !stage.startsWith('upgrade_') &&
    (engineStarting || (progress > 0 && progress < 100));
