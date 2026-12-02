import { DesktopPolicyError } from './session-policy.mjs';
import { DesktopSupervisor } from './supervisor.mjs';

const profileID = /^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const modes = new Set(['nativeAccount', 'officialAPI']);
const deny = code => { throw new DesktopPolicyError(code); };

// Pack supplies the exact task claim and a task-scoped authenticated transport.
// This broker forwards only the three coordination calls. It must receive a
// one-attempt transport that honors cancellation and does not log arguments.
function desktopHubBinding({ taskId, claimToken, callHub }) {
  const send = (method, extra, options) =>
    callHub(method, { task_id: taskId, claim_token: claimToken, ...extra }, options);
  return Object.freeze({
    acquire: (_binding, options) => send('desktop_acquire', { fenced: true }, options),
    verify: ({ generation }, options) => send('desktop_status', { generation }, options),
    release: ({ generation }, options) => send('desktop_release', { generation }, options),
  });
}

// Local scheduler/owner UI boundary. A Provider capability declaration and a
// group task can request eligibility. Only the trusted owner path supplies
// a grant and only Pack resolves the authenticated Profile/task binding.
export function createAgentDesktopCapability({ supervisor, resolveBinding } = {}) {
  if (!(supervisor instanceof DesktopSupervisor) || typeof resolveBinding !== 'function')
    deny('desktop_capability_unavailable');
  return Object.freeze({
    async start({ task, ownerGrant, signal } = {}) {
      if (task?.requiresDesktop !== true) return null;
      if (signal?.aborted) deny('session_inactive');
      if (!ownerGrant) deny('desktop_owner_grant_required');
      const { profileId, taskId } = task;
      if (typeof profileId !== 'string' || !profileID.test(profileId) ||
          !Number.isSafeInteger(taskId) || taskId < 1) deny('desktop_binding_mismatch');
      const identity = Object.freeze({ profileId: profileId.toLowerCase(), taskId });
      let local;
      try { local = await resolveBinding(identity, { signal }); }
      catch { deny('desktop_capability_unavailable'); }
      if (signal?.aborted) deny('session_inactive');
      const { declaration, member, claimToken, callHub } = local ?? {};
      if (declaration?.providerSupportsComputerUse !== true ||
          declaration.profileDeclaresComputerUse !== true ||
          !modes.has(declaration.mode)) deny('desktop_capability_unavailable');
      if (typeof declaration.profileId !== 'string' ||
          declaration.profileId.toLowerCase() !== identity.profileId || local.taskId !== taskId ||
          typeof member !== 'string' || ownerGrant.member !== member ||
          ownerGrant.taskId !== taskId || typeof ownerGrant.profileId !== 'string' ||
          ownerGrant.profileId.toLowerCase() !== identity.profileId ||
          typeof claimToken !== 'string' || !/^[A-Za-z0-9_-]{1,128}$/.test(claimToken) ||
          typeof callHub !== 'function') deny('desktop_binding_mismatch');

      const session = await supervisor.start({ ...ownerGrant, ...identity },
        desktopHubBinding({ taskId, claimToken, callHub }), { signal });
      // Deliberately local. Agent or room publication uses Pack's existing
      // export approval flow and is not implemented by this broker.
      return Object.freeze({
        run: operation => supervisor.execute(session, operation),
        stop: () => supervisor.stop(session),
      });
    },
  });
}
