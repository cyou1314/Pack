"""Assert the exact preloaded trial entry declines migration without mutation."""
import hashlib
import json
import os
from pathlib import Path
import socket
import sqlite3
import stat
import subprocess
import sys

PRODUCT="43db88e446690c478b0c7c0441d849d65429dc5f"
SOURCE_TREE="aa55e469d19e83ef1bc38d8005e51ad3ffdeed73"
OLD_REVISION="0110cdce186495bf8d141f1d40155e7058cb8abe"
ENTRY="Start-Pack-Trial.command"
REFUSAL="trial-launch.py: error: 候选预装运行时不支持试用工作区迁移。"
PROFILE=r"""
(version 1)
(allow default)
(deny network*)
(deny process-exec (literal "/usr/bin/open"))
(deny file-write* (require-all (require-not (subpath (param "QA"))) (require-not (literal "/dev/null"))))
"""

def needed(ok, label):
    if not ok:
        raise RuntimeError(label)


def pack_state(base):
    # Access time isn't a mutation witness because the verification itself reads files.
    # Capture identity, permission and accounting fields, directory entries, all bytes and link targets.
    records={}
    for p in [base,*base.rglob("*")]:
        t=p.lstat()
        mode=t.st_mode
        if stat.S_ISREG(mode):
            with p.open("rb") as f:
                value=hashlib.file_digest(f,"sha256").hexdigest()
        elif stat.S_ISLNK(mode):
            value=os.readlink(p)
        else:
            needed(stat.S_ISDIR(mode),"UNEXPECTED_FILE_TYPE")
            value=None
        records[p.relative_to(base).as_posix()]=(t.st_dev,t.st_ino,mode,t.st_nlink,t.st_uid,t.st_gid,
                                                     t.st_size,t.st_mtime_ns,t.st_ctime_ns,value)
    return records


def sample_older_workspace(path):
    path.parent.mkdir(mode=0o700)
    path.mkdir(mode=0o700)
    db=path/"pack.db"
    dbcon=sqlite3.connect(db)
    try:
        dbcon.execute("CREATE TABLE migration_guard(id INTEGER PRIMARY KEY, fixture TEXT NOT NULL)")
        dbcon.execute("INSERT INTO migration_guard VALUES(1,'owned synthetic previous workspace')")
        dbcon.commit()
        needed(dbcon.execute("PRAGMA quick_check").fetchall()==[("ok",)],"SYNTHETIC_DATABASE")
    finally:
        dbcon.close()
    fixtures={
        ".pack-trial-revision":OLD_REVISION+"\n",
        ".pack-trial-id":"b"*32+"\n",
        ".pack-trial-layout":"1\n",
        ".dispatcher_token":"synthetic-unused-noncredential\n",
        "config.json":json.dumps({"hubUrl":"http://127.0.0.1:8794/mcp",
                                  "token":"synthetic-unused-noncredential",
                                  "ownerToken":"synthetic-unused-owner-noncredential"})+"\n",
        "sentinel.txt":"MIGRATION REFUSAL MUST LEAVE THIS FIXTURE EXACTLY UNCHANGED\n",
    }
    for name,value in fixtures.items():
        (path/name).write_text(value,encoding="utf-8")
    (path/"attachments").mkdir(mode=0o700)
    db.chmod(0o600)


def guard_fence(fence, bundled, cwd, env, outside):
    exercise=r"""
import errno,socket,subprocess,sys
from pathlib import Path
def denied(action):
    try: action()
    except OSError as e:
        if e.errno in (errno.EPERM,errno.EACCES):
            return
        raise
    raise SystemExit("expected deny did not occur")
def network():
    with socket.socket() as s:
        s.connect(("127.0.0.1",int(sys.argv[1])))
denied(network)
denied(lambda:subprocess.run(["/usr/bin/open","-h"],capture_output=True))
denied(lambda:Path(sys.argv[2]).touch())
print("NO_MIGRATION_FENCE_PASS network=denied gui=denied outside_write=denied")
"""
    with socket.socket() as listener:
        listener.bind(("127.0.0.1",0))
        listener.listen(1)
        v=subprocess.run([*fence,bundled,"-I","-B","-c",exercise,str(listener.getsockname()[1]),outside],
                         capture_output=True,text=True,timeout=15,cwd=cwd,env=env)
    needed(v.returncode==0 and not v.stderr and not outside.exists() and
           v.stdout.splitlines()==["NO_MIGRATION_FENCE_PASS network=denied gui=denied outside_write=denied"],
           "FENCE_NOT_PROVED")
    print(v.stdout.strip(),flush=True)


def run(kit, work, boot):
    sys.path.insert(0,str(boot/".github/scripts"))
    from pack_candidate_zip import ditto,inventory
    from pack_listener_audit import audit
    original,digest=inventory(kit,"non-migration-source")
    facts=json.loads((work/"candidate.json").read_text())
    needed(facts["product"]==PRODUCT and facts["product_tree"]==SOURCE_TREE and
           facts["content_tree"]==digest and facts["prior_artifacts_read"]==0,"NOT_EXACT_43DB_CANDIDATE")
    owned=work/"migration-refusal-proof"
    owned.mkdir(mode=0o700)
    moved=owned/"新 候选 Pack 试用"
    ditto(kit,moved)
    inventory(moved,"non-migration-owned-relocated-kit",original)
    sibling=owned/"旧 独立合成工作区"/"Pack-Trial"
    sample_older_workspace(sibling)
    home,temp=owned/"home",owned/"tmp"
    home.mkdir(mode=0o700); temp.mkdir(mode=0o700)
    env={"HOME":str(home),"TMPDIR":str(temp),"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","LC_CTYPE":"UTF-8"}
    fence=["/usr/bin/sandbox-exec","-D",f"QA={owned}","-p",PROFILE]
    guard_fence(fence,moved/"PythonRuntime/bin/python3.12",owned,env,work/"outside-migration-write-canary")
    initial=None
    healthy_base=(pack_state(moved),pack_state(sibling))
    cases=(("check",["--check"]),("upgrade",["--upgrade-from",sibling]),("rollback",["--rollback-upgrade"]))
    for label,args in cases:
        audit("before-"+label)
        result=subprocess.run([*fence,moved/ENTRY,*args],capture_output=True,timeout=45,text=True,
                              cwd=owned,env=env)
        audit("after-"+label)
        if label=="check":
            needed(result.returncode==0 and result.stdout.splitlines()==["试用包校验通过。"] and
                   not result.stderr,"HEALTHY_COMMAND_CHECK")
        else:
            lines=result.stderr.splitlines()
            needed(result.returncode==2 and not result.stdout and lines and lines[0].startswith("usage: trial-launch.py") and
                   lines[-1]==REFUSAL and lines.count(REFUSAL)==1,"NOT_EXACT_PRELOADED_PARSER_REFUSAL")
        # Own fixture remains writable within the fence so accidental writes are detectable.
        current=pack_state(owned)
        if label=="check":
            # The read-only --check may stage its own temporary extraction; the
            # snapshot for refusal begins only after that verified cleanup.
            needed((pack_state(moved),pack_state(sibling))==healthy_base,"CHECK_CHANGED_PROTECTED_PATH")
            initial=current
        if current!=initial:
            print("NO_MIGRATION_STATE_CHANGED",label,"path_count_changed",int(current.keys()!=initial.keys()),
                  "old_sibling_changed",int(any(v!=initial.get(k) for k,v in current.items()
                    if k.startswith(sibling.relative_to(owned).as_posix()))),flush=True)
            raise RuntimeError("STATE_CHANGED")
        for residual in ("Pack-Trial",".trial-runtime",".pack-trial-upgrade-transaction","Pack.app","journal"):
            needed(not os.path.lexists(moved/residual),"TRIAL_RESIDUE")
        needed(not any(home.iterdir()) and not any(temp.iterdir()),"HOME_OR_TMP_RESIDUE")
        print("NO_MIGRATION_CASE_PASS",label,"rc",result.returncode,
              "old_synthetic_unchanged=1 kit_unchanged=1 no_state_created=1 listener_clear=1",flush=True)
    inventory(kit,"after-non-migration-cases",original)
    print("NO_MIGRATION_FINAL_PASS exact_43db=1 parser_refusals=2 hot_migration_accepted=0 uploads=0",flush=True)


if __name__=="__main__":
    os.umask(0o077)
    try:
        run(*(Path(s).resolve(strict=True) for s in sys.argv[1:]))
    except Exception as error:
        import traceback
        frame=traceback.extract_tb(error.__traceback__)[-1]
        value=str(error)
        # No raw child output, credentials, argv or absolute workspace paths.
        code=value if type(error) is RuntimeError and value.isupper() and len(value)<128 else type(error).__name__
        print("NO_MIGRATION_STOP",code,frame.name,frame.lineno,flush=True)
        raise SystemExit(1) from None
