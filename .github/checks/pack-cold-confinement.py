"""Cold entry failure and committed synthetic restart; all tested children deny outbound."""
import asyncio
import contextlib
import errno
import json
import os
from pathlib import Path
import runpy
import re
import signal
import socket
import sqlite3
import subprocess
import sys
import time
from unittest.mock import patch

PRODUCT="0110cdce186495bf8d141f1d40155e7058cb8abe"
ENTRY="Start-Pack-Trial.command"
MARKER_TEXT="pack-cold-restart-inert-receipt"
SEED="首次协作试用：请用两条简短的要点说明今天的工作计划。"
ADDRESS=("127.0.0.1",8794)
PROFILE=r"""
(version 1)
(allow default)
(deny network-outbound)
(deny process-exec (literal "/usr/bin/open"))
(deny file-write* (require-all (require-not (subpath (param "QA"))) (require-not (literal "/dev/null"))))
"""
HELLO="PRODUCER_COMMITTED_COLD_SEED_AND_MARKER"


def needed(ok,label):
    if not ok:
        raise RuntimeError(label)


def db_snapshot(workspace):
    db=workspace/"pack.db"
    with contextlib.closing(sqlite3.connect(db.as_uri()+"?mode=ro", uri=True)) as conn:
        needed(conn.execute("PRAGMA quick_check").fetchall()==[("ok",)],"DATABASE_CHECK")
        needed(conn.execute("PRAGMA foreign_key_check").fetchone() is None,"DATABASE_FOREIGN_KEYS")
        rows=conn.execute(
            "SELECT m.id,m.body FROM messages AS m JOIN rooms AS r ON r.id=m.room_id "
            "WHERE r.name='pack-main' AND m.body IN (?,?) AND m.deleted_at IS NULL ORDER BY m.id",
            (SEED,MARKER_TEXT)).fetchall()
        needed(len(rows)==2 and [s for _,s in rows]==[SEED,MARKER_TEXT],"DUPLICATE_OR_MISSING_MARKERS")
    cfg=json.loads((workspace/"config.json").read_text())
    needed(set(cfg)=={"hubUrl","token","ownerToken"} and cfg["hubUrl"]=="http://127.0.0.1:8794/mcp"
           and len(cfg["ownerToken"])>8,"NOT_LOCAL_TEST_CONFIG")
    needed((workspace/".pack-trial-revision").read_text().strip()==PRODUCT,"WORKSPACE_REVISION")
    return (db.stat().st_dev,db.stat().st_ino,(workspace/".pack-trial-id").read_bytes(),tuple(rows))


def package_fence_test(port,outside):
    with socket.socket() as connection:
        try:
            connection.connect(("127.0.0.1",port))
        except OSError as error:
            needed(error.errno in (errno.EPERM,errno.EACCES),"OUTBOUND_PROBE_UNVERIFIED")
        else:
            raise RuntimeError("OUTBOUND_ALLOWED")
    try:
        subprocess.run(["/usr/bin/open","-h"],capture_output=True)
    except OSError as error:
        needed(error.errno in (errno.EPERM,errno.EACCES),"GUI_PROBE_UNVERIFIED")
    else:
        raise RuntimeError("GUI_EXEC_ALLOWED")
    try:
        outside.touch()
    except OSError as error:
        needed(error.errno in (errno.EPERM,errno.EACCES),"WRITE_PROBE_UNVERIFIED")
    else:
        raise RuntimeError("OUTSIDE_WRITE_ALLOWED")
    print("COLD_FENCE_PASS outbound_denied=1 gui_denied=1 outside_write_denied=1",flush=True)


def synthetic_producer(kit,workspace):
    import fastmcp
    import fastmcp.client.transports
    sys.path.insert(0,str(kit/"Hub"))
    source=runpy.run_path(str(kit/"Hub/mac-trial.py"))
    # Match the two local flags exact mac-trial.py sets in its production main().
    os.environ["PACK_COLLABORATION_EXECUTOR_TRANSPORT"]="1"
    os.environ["PACK_HUB_TIME_OFFSET"]="0"
    real_client=fastmcp.Client
    print("COLD_PRODUCER_BEGIN",flush=True)
    mode=[]
    observed=[]
    def make_transport(url,headers):
        needed(url==source["URL"] and set(headers)=={"Authorization"},"NONLOCAL_PROVISION")
        needed(headers["Authorization"].startswith("Bearer "),"PROVISION_AUTH")
        return headers["Authorization"]
    def setup_bootstrap(listener, stage, revision):
        needed(listener is None and not workspace.exists() and stage.parent==workspace.parent and revision==PRODUCT,
               "UNEXPECTED_SYNTHETIC_BOOTSTRAP_SCOPE")
        mode.append("synthetic_memory_only")
        hub=source["initialize_hub"](stage)
        server=hub.build_server()
        class MemoryWithProductionAuth:
            def __init__(self,auth):
                self.auth=auth
                self.client=real_client(server)
            async def __aenter__(self):
                await self.client.__aenter__()
                return self
            async def __aexit__(self,*args):
                return await self.client.__aexit__(*args)
            async def call_tool(self,name,args):
                observed.append(name)
                print("COLD_PROVISION_PHASE",name,flush=True)
                with patch("fastmcp.server.dependencies.get_http_headers",return_value={"authorization":self.auth}):
                    return await self.client.call_tool(name,args)
        token=(stage/".dispatcher_token").read_text().strip()
        with patch.object(fastmcp,"Client",MemoryWithProductionAuth), \
             patch.object(fastmcp.client.transports,"StreamableHttpTransport",make_transport):
            asyncio.run(source["provision"](stage/source["CONFIG"],token,revision))
        source["verify_staged_database"](stage)
    # Actual resolver, stages, production provision/tool guards and atomic publication.
    # Only the HTTP transport and its supervised bootstrap callback are replaced here.
    underlying=source["resolve_workspace"].__globals__
    with patch.dict(underlying,{"bootstrap":setup_bootstrap}):
        source["resolve_workspace"](None,workspace,PRODUCT)
    print("COLD_PRODUCER_WORKSPACE_PUBLISHED",flush=True)
    needed(mode==["synthetic_memory_only"] and
           observed==["member_register","collaboration_executor_status","room_post"],"EXPECTED_PROVISIONING_CALLS")
    server=source["initialize_hub"](workspace).build_server()
    token=json.loads((workspace/"config.json").read_text())["ownerToken"]
    async def write():
        async with real_client(server) as client:
            with patch("fastmcp.server.dependencies.get_http_headers",return_value={"authorization":"Bearer "+token}):
                await client.call_tool("room_post",{"room":"pack-main","body":MARKER_TEXT})
    asyncio.run(write())
    print("COLD_PRODUCER_MARKER_RETURNED",flush=True)
    db_snapshot(workspace)
    print(HELLO,flush=True)
    while True:
        time.sleep(1)


def wait_text(proc,path,text,limit):
    end=time.monotonic()+limit
    while time.monotonic()<end:
        if proc.poll() is not None:
            # Allow only fixed milestone/error-category lines; never relay the raw child log.
            for line in path.read_text(encoding="utf-8",errors="replace").splitlines():
                if re.fullmatch(r"COLD_(PRODUCER_[A-Z_]+|PROVISION_PHASE [a-z_]+|GATE_STOP produce [A-Za-z_]+ [a-z_]+ [0-9]+)",line):
                    print(line,flush=True)
            raise RuntimeError("CHILD_EXITED_BEFORE_MILESTONE")
        if text in path.read_text(encoding="utf-8",errors="replace"):
            return
        time.sleep(0.05)
    raise RuntimeError("MILESTONE_TIMEOUT")


def orchestrate(kit,work,bootstrap):
    sys.path.insert(0,str(bootstrap/".github/scripts"))
    from pack_candidate_zip import ditto,inventory
    from pack_listener_audit import audit
    seed=json.loads((work/"candidate.json").read_text())
    baseline,digest=inventory(kit,"start-cold-restart")
    needed(seed["product"]==PRODUCT and seed["content_tree"]==digest and seed["prior_artifacts_read"]==0,
           "NOT_EXACT_SOURCE_ONLY_KIT")
    qa=work/"cold-check"
    qa.mkdir(mode=0o700)
    copy=qa/"新目录 Pack 试用"
    ditto(kit,copy)
    inventory(copy,"cold-entry-copy",baseline)
    py=copy/"PythonRuntime/bin/python3.12"
    script=Path(__file__).resolve()
    home=qa/"home"
    scratch=qa/"tmp"
    home.mkdir(mode=0o700)
    scratch.mkdir(mode=0o700)
    fence=["/usr/bin/sandbox-exec","-D",f"QA={qa}","-p",PROFILE]
    env={"HOME":str(home), "TMPDIR":str(scratch), "PATH":"/usr/bin:/bin:/usr/sbin:/sbin",
         "LC_CTYPE":"UTF-8"}
    outside=work/"denied-outside-write"
    with socket.socket() as canary:
        canary.bind(("127.0.0.1",0))
        canary.listen(1)
        subprocess.run([*fence,py,"-I","-B",script,"canary",str(canary.getsockname()[1]),outside],
                       env=env,cwd=qa,check=True,timeout=15)
    needed(not outside.exists(),"CANARY_OUTSIDE_RESIDUE")
    actual=copy/"Pack-Trial"
    needed(not actual.exists() and not (copy/".trial-runtime").exists(),"ENTRY_NOT_COLD")
    audit("cold-before")
    entry=subprocess.Popen([*fence,copy/ENTRY],env=env,cwd=qa,start_new_session=True,
                           stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    try:
        entry.communicate(timeout=50)
    except subprocess.TimeoutExpired:
        if entry.poll() is None:
            os.killpg(entry.pid,signal.SIGKILL)
            entry.communicate(timeout=10)
        raise RuntimeError("COLD_ENTRY_PROCESS_GROUP_TIMEOUT") from None
    audit("cold-after")
    stages=list(copy.glob(".Pack-Trial.initializing-*"))
    diag=copy/".trial-runtime/hub-last-error.log"
    print("COLD_ENTRY_WITNESS", "rc",entry.returncode, "workspace",int(actual.exists()),
          "owned_stages",len(stages),"diagnostic",int(diag.is_file()),flush=True)
    needed(entry.returncode==1 and not actual.exists() and len(stages)==1
           and stages[0].is_dir() and not stages[0].is_symlink() and not (stages[0]/".pack-trial-revision").exists()
           and diag.is_file(),"COLD_FAILURE_NOT_AT_ATOMIC_PUBLISH_BOUNDARY")
    raw=diag.read_text(encoding="utf-8",errors="replace")
    print("COLD_DIAGNOSTIC_WITNESS", "bootstrap",int("first-run setup did not finish" in raw),
          "socket_error",int(any(s in raw for s in ("Operation not permitted","Permission denied",
                                                   "All connection attempts failed"))),flush=True)
    needed("first-run setup did not finish" in raw and ("Operation not permitted" in raw or
           "Permission denied" in raw or "All connection attempts failed" in raw),"UNEXPECTED_COLD_FAILURE")
    needed(not any(home.iterdir()) and not any(scratch.iterdir()),"COLD_HOME_OR_TMP_RESIDUE")
    print("COLD_ENTRY_BLOCKED_BEFORE_PUBLISH no_workspace=1 no_listener=1 gui=0 owned_private_stage=1",flush=True)
    case=qa/"synthetic"
    case.mkdir(mode=0o700)
    workspace=case/"Pack-Trial"
    producer_log=qa/"producer.log"
    with producer_log.open("xb") as stream:
        producer=subprocess.Popen([*fence,py,"-I","-B",script,"produce",copy,workspace],
                                  env=env,cwd=qa,stdout=stream,stderr=stream)
    try:
        wait_text(producer,producer_log,HELLO,45)
        before=db_snapshot(workspace)
        needed(producer.poll() is None,"PRODUCER_NOT_ALIVE")
        producer.kill()
        needed(producer.wait(timeout=10)==-signal.SIGKILL,"NOT_HARD_KILLED")
    finally:
        if producer.poll() is None:
            producer.kill()
            producer.wait(timeout=10)
    audit("after-producer-kill")
    # A fresh, unmodified packaged Hub CLI now starts on the committed workspace.
    reopened_log=qa/"reopened.log"
    with reopened_log.open("xb") as stream:
        revived=subprocess.Popen([*fence,py,"-B","-E","-s",copy/"Hub/mac-trial.py",workspace],
                                 env=env,cwd=qa,stdout=stream,stderr=stream)
    try:
        wait_text(revived,reopened_log,"Test Hub ready at http://127.0.0.1:8794/mcp",45)
        audit("synthetic-reopen-live-exact",revived.pid)
        needed(db_snapshot(workspace)==before,"SYNTHETIC_PERSISTENCE")
    finally:
        if revived.poll() is None:
            revived.terminate()
            try:
                revived.wait(timeout=10)
            except subprocess.TimeoutExpired:
                revived.kill()
                revived.wait(timeout=10)
                raise RuntimeError("HUB_NORMAL_TEARDOWN_FAILED")
    audit("cold-final")
    needed(not (copy/".trial-runtime/venv").exists(),"UNEXPECTED_RUNTIME_INSTALL")
    inventory(kit,"after-independent-cold-fixtures",baseline)
    print("SYNTHETIC_COLD_RESTART_PASS seed_once=1 marker_once=1 same_db=1 sqlite_ok=1 hard_kill=1 loopback_released=1",
          flush=True)
    print("SCOPE exact_packaged_launch_failure_plus_synthetic_in_memory_cold_provision; real_successful_Finder=0 "
          "real_bootstrap_HTTP=0 user_data=0 official_accounts=0 artifact_upload=0",flush=True)


if __name__=="__main__":
    os.umask(0o077)
    try:
        mode=sys.argv[1]
        if mode=="canary":
            package_fence_test(int(sys.argv[2]),Path(sys.argv[3]))
        elif mode=="produce":
            synthetic_producer(*(Path(f).absolute() for f in sys.argv[2:]))
        elif mode=="orchestrate":
            orchestrate(*(Path(f).resolve(strict=True) for f in sys.argv[2:]))
        else:
            raise RuntimeError("INVALID_MODE")
    except Exception as error:
        # Never echo raw child logs, credentials, argv paths or SQL contents.
        import traceback
        frame=traceback.extract_tb(error.__traceback__)[-1]
        why=str(error) if type(error) is RuntimeError and str(error).isupper() and len(str(error))<96 else type(error).__name__
        print("COLD_GATE_STOP",sys.argv[1],why,frame.name,frame.lineno,flush=True)
        raise SystemExit(1) from None
