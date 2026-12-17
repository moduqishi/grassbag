import assert from 'node:assert/strict';
import test from 'node:test';
import { mountPhoneTools } from '../lib/phone-tools.js';

test('virtual display tool and its live system guidance do not offer a model handoff to main', t => {
  const byName = new Map();
  const promptSections = [];
  const tools = { register(def) { byName.set(def.name, def); return () => byName.delete(def.name); } };
  const prompt = { getSectionOrder: () => 60, section: s => { promptSections.push(s); return () => {}; } };
  const get = key => key === 'tools' ? tools : key === 'systemPrompt' ? prompt : null;
  const mounted = mountPhoneTools({
    get,
    inject(keys, install) {
      install({ tools, systemPrompt: prompt, get, effect: register => register() });
      return () => {};
    },
  }, {
    socketPath: '/nonexistent/readonly-handoff-fixture.sock',
    token: 'synthetic-local-test',
    request() { assert.fail('Tool registration must not contact a device'); },
  });
  t.after(() => mounted.dispose());
  const manage = byName.get('phone_virtual_display');
  assert.deepEqual(manage.parameters.properties.action.enum,
    ['status', 'start', 'stop', 'show_monitor', 'hide_monitor']);
  const guidance = promptSections.map(s => s.text()).join('\n');
  assert.match(guidance, /only the user.*切回主屏/i);
  assert.match(guidance, /wait for the user/i);
  assert.match(guidance, /do not switch or retry on the main screen/i);
  assert.doesNotMatch(guidance, /bring_to_main|Use .display: "main"/i);
});
