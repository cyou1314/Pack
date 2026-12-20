"""Verify relocated packaged presence bytes and exact no-network synthetic Hub loading."""
import asyncio
import base64
import contextlib
import hashlib
import importlib
import io
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import sys
from unittest.mock import patch

PRODUCT="69befa75e3c11c9c2a277ed58888249969b4486d"
TREE="9bd3b17dd42923838131e91d4b2f063c935a4f9d"
PRESENCE="bece52ff507426268f9e539a4ccf88c8b4e9e020"
MAC_TRIAL="f3ee4922d8f308173cd766492e4396dc658b4673"
FIXTURE="b3281a61385d969fdc24ab06bc6b3b6c1c5cd87f"
WORKSPACE_ID="cd"*16
PROFILE=r"""
(version 1)
(allow default)
(deny network*)
(deny process-exec (literal "/usr/bin/open"))
(deny file-write* (require-all (require-not (subpath (param "QA"))) (require-not (literal "/dev/null"))))
"""


def required(ok,label):
    if not ok:
        raise RuntimeError(label)


def git_blob(b):
    # Git's public artifact ID, only for source and bundle provenance.
    return hashlib.sha1(b"blob %d\0" % len(b)+b,usedforsecurity=False).hexdigest()


def payload(answer):
    required(not getattr(answer,"is_error",False),"MCP_CALL_FAILED")
    return answer.structured_content or json.loads(answer.content[0].text)


def test_registered_route(src, presence, qa):
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    from fastmcp import Client
    import uvicorn

    sandbox_workspace=qa/"synthetic-workspace"
    sandbox_workspace.mkdir(mode=0o700)
    hub=src["initialize_hub"](sandbox_workspace)
    dispatch=(sandbox_workspace/".dispatcher_token").read_text().strip()
    for name,value in ((src["CONFIG"],json.dumps({"hubUrl":src["URL"],"token":dispatch})+"\n"),
                       (src["MARKER"],PRODUCT+"\n"),(src["INSTANCE_ID"],WORKSPACE_ID+"\n"),
                       (src["LAYOUT"],"1\n")):
        src["write_new"](sandbox_workspace/name,value)

    root=hub.build_server
    servers=[]
    witness=object()
    checks=[]

    def build_and_record():
        server=root()
        servers.append(server)
        return server

    class InMemoryBoundary:
        """Only the HTTP socket server is replaced, not production tool registration/guards."""
        def __init__(self, config):
            self.started=True
            self.should_exit=False

        async def serve(self, *, sockets):
            required(sockets==[witness] and len(servers)==1,"SYNTHETIC_SERVE_BOUNDARY")
            async with Client(servers[0]) as client:
                tools=await client.list_tools()
                required(sum(x.name=="trial_device_presence" for x in tools)==1,"TRIAL_TOOL_NOT_REGISTERED")
                with patch("fastmcp.server.dependencies.get_http_headers",
                           return_value={"authorization":"Bearer "+dispatch}):
                    owner=payload(await client.call_tool("member_register",{"name":"owner"}))
                key=Ed25519PrivateKey.generate()
                public=key.public_key().public_bytes_raw()
                nonce="ef"*16
                packet=json.dumps({"action":"register","workspace":WORKSPACE_ID,"nonce":nonce,
                                   "ticket":"","target":"","key":public.hex()})
                proof=key.sign(b"PackTrialPresenceRequest/v1|"+packet.encode()).hex()
                digest=hashlib.sha256(packet.encode()).hexdigest()
                challenge=sandbox_workspace/(".pack-presence-"+nonce)
                src["write_new"](challenge,digest)
                with patch("fastmcp.server.dependencies.get_http_headers",
                           return_value={"authorization":"Bearer "+owner["token"]}):
                    answer=payload(await client.call_tool("trial_device_presence",{"packet":packet,"proof":proof}))
                receipt=json.loads(base64.b64decode(answer["payload"]))
                required(receipt["workspace"]==WORKSPACE_ID and receipt["digest"]==digest and
                         receipt["devices"]==[{"id":hashlib.sha256(public).hexdigest(),"age":-1}],"TRIAL_ROUTE_REPLY")
                required(challenge.read_bytes().startswith(digest.encode()) and
                         len(challenge.read_bytes())==96,"TRIAL_CONSENT_PIN")
                challenge.unlink()
                checks.append("packaged-loopback-tool-in-memory")

    # The assembled launcher module's real serve() imports this module from the
    # relocated Hub path and registers it on its actual FastMCP tool registry.
    # Do not call any HTTP transport or bind the real Hub on this fixture.
    with patch.object(hub,"build_server",build_and_record), \
         patch.object(presence,"register",wraps=presence.register) as registered, \
         patch.object(uvicorn,"Server",InMemoryBoundary), \
         contextlib.redirect_stdout(io.StringIO()):
        asyncio.run(src["serve"](witness,sandbox_workspace,PRODUCT))
        required(registered.call_count==1 and registered.call_args.args[1] is hub and
                 registered.call_args.args[2:]==(sandbox_workspace,WORKSPACE_ID),"PACKAGED_HUB_IMPORT_OR_REGISTER")
    required(checks==["packaged-loopback-tool-in-memory"],"TRIAL_ROUTE_NOT_EXERCISED")
    print("PACKAGED_HUB_PRESENCE_ROUTE_PASS imported_exact_module=1 real_registry=1 in_memory_transport=1",flush=True)


def offline_kit(kit, qa, fixture):
    module_path=kit/"Hub/workspace_presence.py"
    trial_path=kit/"Hub/mac-trial.py"
    required(git_blob(module_path.read_bytes())==PRESENCE and git_blob(trial_path.read_bytes())==MAC_TRIAL
             and git_blob(fixture.read_bytes())==FIXTURE,"WORKER_BLOB_IDENTITY")
    sys.path.insert(0,str(kit/"Hub"))
    package=importlib.import_module("workspace_presence")
    required(Path(package.__file__).resolve(strict=True)==module_path,"IMPORTED_WRONG_MODULE")
    # The previously reviewed clock fixture signs/enrolls only synthetic local
    # instances. Nothing in the test requires any actual provider or connection.
    runpy.run_path(str(fixture))
    src=runpy.run_path(str(trial_path))
    test_registered_route(src,package,qa)


def main(kit, work, product, bootstrap):
    sys.path.insert(0,str(bootstrap/".github/scripts"))
    from pack_candidate_zip import inventory,sha
    from pack_listener_audit import audit

    before,digest=inventory(kit,"presence-probe-input")
    pin=json.loads((work/"candidate.json").read_text())
    source=product/"hub/workspace_presence.py"
    packaged=kit/"Hub/workspace_presence.py"
    fixture=product/"hub/test_presence_wall_clock_fixture.py"
    required(pin["product"]==PRODUCT and pin["product_tree"]==TREE and pin["prior_artifacts_read"]==0
             and pin["content_tree"]==digest,"NOT_EXACT_CANDIDATE")
    required(source.read_bytes()==packaged.read_bytes() and git_blob(packaged.read_bytes())==PRESENCE
             and pin["presence_git_blob"]==PRESENCE and sha(packaged)==pin["presence_module"],
             "PACKAGED_PRESENCE_DIFF")
    required("Hub/workspace_presence.py" in before,"NO_PACKAGED_PRESENCE")

    qa=work/"packaged-presence-probe"
    qa.mkdir(mode=0o700)
    home,tmp=qa/"home",qa/"tmp"
    home.mkdir(mode=0o700); tmp.mkdir(mode=0o700)
    env={"HOME":str(home),"TMPDIR":str(tmp),"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","LC_CTYPE":"UTF-8"}
    fence=["/usr/bin/sandbox-exec","-D",f"QA={qa}","-p",PROFILE]
    python=kit/"PythonRuntime/bin/python3.12"
    probe=r"""
import errno,socket,subprocess,sys
from pathlib import Path
def deny(fn):
    try: fn()
    except OSError as e:
        if e.errno in (errno.EPERM,errno.EACCES):
            return
        raise
    raise SystemExit("check not denied")
def net():
    with socket.socket() as s:
        s.connect(("127.0.0.1",int(sys.argv[1])))
deny(net)
deny(lambda:subprocess.run(["/usr/bin/open","-h"],capture_output=True))
deny(lambda:Path(sys.argv[2]).touch())
print("PACKAGED_PRESENCE_FENCE_PASS")
"""
    outside=work/"packaged-presence-denied-write"
    with socket.socket() as listener:
        listener.bind(("127.0.0.1",0))
        listener.listen(1)
        canary=subprocess.run([*fence,python,"-I","-B","-c",probe,str(listener.getsockname()[1]),outside],
                              env=env,cwd=qa,text=True,capture_output=True,timeout=20)
    required(canary.returncode==0 and not canary.stderr and not outside.exists() and
             canary.stdout.splitlines()==["PACKAGED_PRESENCE_FENCE_PASS"],"PROBE_FENCE_FAILED")
    print(canary.stdout.strip(),flush=True)
    audit("presence-before")
    checked=subprocess.run([*fence,python,"-I","-B",Path(__file__).resolve(),"worker",kit,qa,fixture],
                           env=env,cwd=qa,capture_output=True,text=True,timeout=75)
    # Emit only deliberately classified milestones, never raw child logs.
    for line in checked.stdout.splitlines():
        if line.startswith(("PACKAGED_HUB_PRESENCE_ROUTE_PASS ","PASS local presence: ","PRESENCE_STOP ")):
            print(line,flush=True)
    required(checked.returncode==0 and
        checked.stdout.splitlines().count("PASS local presence: observed stale sample cannot revive; valid new beat renews, consent and ticket/revoke guards held")==1
        and checked.stdout.splitlines().count("PACKAGED_HUB_PRESENCE_ROUTE_PASS imported_exact_module=1 real_registry=1 in_memory_transport=1")==1,
        "PACKAGED_PRESENCE_CASES_NOT_PASSED")
    audit("presence-after")
    required(inventory(kit,"presence-probe-output",before)[1]==digest,"KIT_MUTATED")
    print("PACKAGED_PRESENCE_FINAL_PASS read_old_artifact=0 network=denied fresh_local_beat_only=1 actual_device_test=0 upload=0",
          "zip_sha256="+sha(work/"Pack-69befa7-internal.zip"),flush=True)


if __name__=="__main__":
    os.umask(0o077)
    try:
        cmd={"probe":main,"worker":offline_kit}[sys.argv[1]]
        cmd(*(Path(x).resolve(strict=True) for x in sys.argv[2:]))
    except Exception as error:
        # Raw exceptions can contain child context; never emit them.
        import traceback
        frame=traceback.extract_tb(error.__traceback__)[-1]
        val=str(error)
        label=val if type(error) is RuntimeError and val.isupper() and len(val)<96 else type(error).__name__
        print("PRESENCE_STOP",sys.argv[1],label,frame.name,frame.lineno,flush=True)
        raise SystemExit(1) from None
