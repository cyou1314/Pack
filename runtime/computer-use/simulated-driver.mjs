import { ComputerUseDriver } from './driver.mjs';

export const simulatedDesktopTarget = Object.freeze({ appId: 'com.example.PackFixture',
  windowId: 'pack-fixture-window', instanceId: 'pack-fixture-instance' });
const baseWindow = Object.freeze({ ...simulatedDesktopTarget, width: 32, height: 24 });

// This fixture has no OS, browser, filesystem, provider or network calls.
export function createSimulatedComputerUseDriver() {
  let active = false;
  let label = 'Fixture ready';
  return new ComputerUseDriver({
    kind: 'simulated',
    capabilities: ['readAX', 'captureWindow', 'click', 'typeText', 'pressKey'],
    health: async () => true,
    start({ signal }) {
      signal.throwIfAborted();
      active = true;
      label = 'Fixture ready';
    },
    resolveTarget: async selector => active && selector === simulatedDesktopTarget.windowId ? baseWindow : null,
    readAX({ assertCurrent }) {
      assertCurrent();
      return { role: 'window', label, children: [] };
    },
    captureWindow({ assertCurrent }) {
      assertCurrent();
      return { width: 32, height: 24, rgba: new Uint8Array(32 * 24 * 4).fill(255) };
    },
    click({ assertCurrent, parameters }) {
      assertCurrent();
      label = `Clicked ${parameters.x},${parameters.y}`;
      return true;
    },
    typeText({ assertCurrent, parameters }) {
      assertCurrent();
      // The fixture keeps only the size, even when a caller supplies text.
      label = `Typed ${Buffer.byteLength(parameters.text)} bytes`;
      return true;
    },
    pressKey({ assertCurrent, parameters }) {
      assertCurrent();
      label = `Pressed ${parameters.key}`;
      return true;
    },
    stop() {
      active = false;
      label = '';
      return { quiescent: true };
    },
  });
}
