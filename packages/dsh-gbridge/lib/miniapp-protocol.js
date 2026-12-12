// The subscription is a compatibility signal on an already authenticated
// socket, not a permission grant. Never select one of several Apps by chance.
export const miniAppChannel = 'miniapp:v2';
export function miniAppRoute(hub) {
  const apps = Array.from(hub?.clients?.values?.() ?? []).filter(client =>
    client?.welcomed === true && client.channels?.has('host') &&
    (client.channels.has(miniAppChannel) || client.clientId?.startsWith('grassbag-')));
  if (!apps.length) return { reason: 'offline', error: '请打开 GrassBag，连接当前 DSH 后重试。' };
  if (apps.length > 1) return { reason: 'ambiguous', error: '有多个 GrassBag 窗口连接，请只保留需要操作的设备或窗口。' };
  if (!apps[0].channels.has(miniAppChannel)) {
    return { reason: 'legacy', error: '当前 App 不支持安全预检。请将 GrassBag 和电脑端插件更新到配套版本。' };
  }
  return { client: apps[0] };
}
