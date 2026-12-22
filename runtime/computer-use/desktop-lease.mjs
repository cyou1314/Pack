import { execFileSync } from 'node:child_process';
import { constants, closeSync, fstatSync, fsyncSync, lstatSync, openSync,
  readFileSync, realpathSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { DesktopPolicyError } from './session-policy.mjs';

const uuid = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const directories = {
  darwin: '/Library/Application Support/Pack/ComputerUse',
  linux: '/var/lib/pack/computer-use',
};

function bootIdentifier() {
  if (process.platform === 'darwin') {
    return execFileSync('/usr/sbin/sysctl', ['-n', 'kern.bootsessionuuid'],
      { encoding: 'utf8', timeout: 1000, stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  }
  if (process.platform === 'linux') return readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim();
  throw new DesktopPolicyError('desktop_lease_unavailable');
}

// The installed runner must use one provisioned, canonical host directory.
// root and getBootId are trusted dependency inputs, including for fixtures.
export function acquireDesktopLease(sessionId, {
  root = directories[process.platform], getBootId = bootIdentifier,
} = {}) {
  let bootId, directory;
  try {
    bootId = getBootId();
    directory = lstatSync(root);
    if (!uuid.test(sessionId) || !uuid.test(bootId) || realpathSync(root) !== root ||
        !directory.isDirectory() || directory.uid !== process.getuid() ||
        (directory.mode & 0o777) !== 0o700) throw new Error();
  } catch {
    throw new DesktopPolicyError('desktop_lease_unavailable');
  }

  // An actual host reboot ends every process from the previous boot.
  // Old markers are preserved. Same-boot markers are never taken over by PID.
  const path = join(root, `desktop-${bootId.toLowerCase()}.lock`);
  let fd, owned;
  try {
    fd = openSync(path, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL |
      constants.O_NOFOLLOW, 0o600);
    owned = fstatSync(fd);
    writeFileSync(fd, JSON.stringify({ sessionId }));
    fsyncSync(fd);
    const directoryFd = openSync(root, constants.O_RDONLY | constants.O_DIRECTORY |
      constants.O_NOFOLLOW);
    try { fsyncSync(directoryFd); } finally { closeSync(directoryFd); }
  } catch (error) {
    if (fd !== undefined) closeSync(fd);
    if (error.code === 'EEXIST') {
      let existing;
      try { existing = lstatSync(path); } catch {}
      if (existing?.isFile() && existing.nlink === 1 && existing.uid === process.getuid() &&
          (existing.mode & 0o777) === 0o600) throw new DesktopPolicyError('desktop_lease_held');
    }
    throw new DesktopPolicyError('desktop_lease_unavailable');
  }

  function assertHeld() {
    try {
      if (fd === undefined) throw new Error();
      const current = lstatSync(path);
      const parent = lstatSync(root);
      if (!parent.isDirectory() || parent.ino !== directory.ino || parent.dev !== directory.dev ||
          parent.uid !== directory.uid || (parent.mode & 0o777) !== 0o700 ||
          !current.isFile() || current.ino !== owned.ino || current.dev !== owned.dev ||
          current.uid !== owned.uid || current.nlink !== 1 || (current.mode & 0o777) !== 0o600)
        throw new Error();
    } catch {
      throw new DesktopPolicyError('desktop_lease_lost');
    }
  }

  return Object.freeze({
    assertHeld,
    release() {
      assertHeld();
      try {
        unlinkSync(path);
      } catch {
        throw new DesktopPolicyError('desktop_lease_lost');
      } finally {
        closeSync(fd);
        fd = undefined;
      }
    },
  });
}
