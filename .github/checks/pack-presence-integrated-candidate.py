"""Rebuild exact internal Pack sources from reviewed Git and upstream wheels, without a prior artifact."""
import concurrent.futures
import email
import errno
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import runpy
import shutil
import socket
import subprocess
import sys
import tempfile
import zipfile
from urllib.parse import unquote, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

P = Path("product").resolve(strict=True)
O = Path("bootstrap").resolve(strict=True)
W = Path(sys.argv[2]).resolve(strict=True)
sys.path.insert(0, str(O / ".github/scripts"))
from pack_candidate_zip import build, doctor, ditto, inspect_zip, inventory, require, sha

PRODUCT = "69befa75e3c11c9c2a277ed58888249969b4486d"
BOOT = "885ec1a54739949656630ad5f9e0ed8a8b22a0fa"
ROOT = W / "current" / "Pack 试用"
PRIME = ROOT / "PythonRuntime"
MOVED = W / "relocated" / "已搬迁 Pack 试用"
ZIP = W / "Pack-69befa7-internal.zip"
ARCH_APP = W / "fresh" / "Pack.app"
SRC_BIN = P / "app/.build/debug/PackApp"
PINS = Path(__file__).with_name("pack-wheel-sources-arm64-cp312.json").resolve(strict=True)
PINS_SHA = "0432259ba4796099b2726b51b02b66fcec631bbadc7f8f976daebf33ea88ca49"
LOCK_SHA = "65cb47735454bb757e1fe0f9e60e526b4cbb67a2813ec1622e11410c2eb3032f"
WHEELHOUSE_SHA = "893dc3c5941ea318e141d7cb5a45586dae9a6284a877ad7b24d799797f450187"
INPUTS = W / "public-inputs"
RUNTIME_NAME = "cpython.tar.gz"
RUNTIME_URL = ("https://github.com/astral-sh/python-build-standalone/releases/download/20261215/"
               "cpython-3.12.16%2B20261215-aarch64-apple-darwin-install_only.tar.gz")
ALLOWED_RELEASE_CDNS = {"release-assets.githubusercontent.com", "objects.githubusercontent.com"}
BOOTSTRAP_HASHES = {
    "app/trial-launch.py": "7702bad7609717647f9b671a307a6fbae39af480",
    "installer/Start-Pack-Candidate.command.in": "99460e61637920bea168539f290b9900e0bb012f",
    "installer/build_trial_candidate.py": "55d690998e51b3adfb62375f226b32bdc51a6bc9",
    ".github/scripts/pack_candidate_zip.py": "cbf6ba585348043686944c24d3b45645e3c39619",
    ".github/scripts/pack_doctor_recheck.py": "3c088347174b6138d2b7ffd2f7e3e885f3e3ee07",
    ".github/scripts/pack_listener_audit.py": "88ec3a4bd307e6b08ffe4a0e24cf4ee6df7aa42b",
}
HUB = {str(p) for p in build.trial.FILES if p.startswith("Hub/") and p.endswith(".py")}
PRESENCE_PATH = "Hub/workspace_presence.py"
PRESENCE_BLOB = "bece52ff507426268f9e539a4ccf88c8b4e9e020"


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args]).strip().decode("ascii")


def identities():
    require(git(P,"rev-parse","HEAD") == PRODUCT and git(O,"rev-parse","HEAD") == BOOT, "SOURCE_REF")
    # Build products under .build are untracked; no tracked changes allowed.
    for repo in [P, O]:
        subprocess.run(["git","-C",repo,"diff","--quiet","HEAD","--"],check=True)
    require(git(P,"rev-parse","HEAD^{tree}") == "9bd3b17dd42923838131e91d4b2f063c935a4f9d", "PRODUCT_TREE")
    require(git(P,"rev-parse","HEAD:app/Tests") == "9fb5b71bbec473ca589d920ee95fe3984674a6a6", "PRODUCT_TEST_TREE")
    require(git(P,"hash-object","app/Sources/PackApp/WorkspaceMediaBackupController.swift") ==
            "9e6475ee6db12b8154c20e7cb3e0ecf81bfc8d77", "MEDIA_REPAIR_SOURCE")
    require(git(P,"rev-parse","HEAD:app/Sources") == "4a018bb70eff595e00ff8c9abd51306d9a56ea8a", "SWIFT_SOURCE")
    require(PRESENCE_PATH in HUB and git(P,"hash-object","hub/workspace_presence.py")==PRESENCE_BLOB,
            "PRESENCE_ALLOWLIST_OR_SOURCE")
    require(git(P,"rev-parse","HEAD:hub/hub.py") == "5c82d99a81109e03dec3ac74934b9f8241f879d7", "HUB_SOURCE")
    for rel, expected in BOOTSTRAP_HASHES.items():
        require(git(O,"hash-object",rel)==expected and git(O,"rev-parse","HEAD:"+rel)==expected,"BOOTSTRAP_SOURCE")


def wheel_host(uri, filename):
    u=urlsplit(uri)
    return (u.scheme=="https" and u.netloc=="files.pythonhosted.org"
            and not (u.query or u.fragment) and u.path.startswith("/packages/")
            and not {".",".."}.intersection(u.path.split("/"))
            and unquote(u.path.rsplit("/",1)[-1])==filename)


def pin_inputs():
    require(sha(PINS)==PINS_SHA,"WHEEL_SOURCE_MANIFEST_CHANGED")
    o=json.loads(PINS.read_text(encoding="utf-8"))
    require(set(o)=={"format","lock","target","wheels"} and o["format"]=="pack-wheel-sources-v1"
            and o["target"]=="macOS-arm64-cpython312","WRONG_INPUT_FORMAT_OR_TARGET")
    lock=o["lock"].encode("ascii")
    require(hashlib.sha256(lock).hexdigest()==LOCK_SHA and len(lock)==1142,"LOCK_CHANGED")
    key=lambda n:re.sub(r"[-_.]+","-",n).lower()
    pins={}
    for line in lock.decode("ascii").splitlines():
        m=re.fullmatch(r"([A-Za-z0-9_.-]+)==([A-Za-z0-9.+_-]+)",line)
        require(m is not None and key(m[1]) not in pins,"INVALID_PIN")
        pins[key(m[1])]=m[2]
    package_map,names,total={},[],0
    for name,package,version,size,digest,url in o["wheels"]:
        require(re.fullmatch(r"[A-Za-z0-9_.+-]+\.whl",name) and
                re.fullmatch(r"[a-f0-9]{64}",digest) and type(size)==int and 0<size<=16*1024**2
                and wheel_host(url,name) and key(package) not in package_map,"INVALID_WHEEL_PIN")
        names.append(name)
        total+=size
        package_map[key(package)]=version
    require(len(names)==len(set(n.casefold() for n in names))==62
            and names==sorted(names) and len(pins)==62 and pins==package_map and total==16571661,"PIN_SET")
    return lock,o["wheels"]


class ApprovedRedirect(HTTPRedirectHandler):
    def __init__(self, runtime):
        self.runtime=runtime
    def redirect_request(self, req, fp, code, message, headers, newurl):
        u=urlsplit(newurl)
        require(self.runtime and u.scheme=="https" and u.netloc in ALLOWED_RELEASE_CDNS
                and not u.fragment,"UNAPPROVED_REDIRECT")
        return super().redirect_request(req,fp,code,message,headers,newurl)


def acquire(url, limit, *, runtime=False):
    if runtime:
        require(url==RUNTIME_URL,"UNAPPROVED_RUNTIME_URL")
    op=build_opener(ApprovedRedirect(runtime))
    req=Request(url,headers={"Accept-Encoding":"identity","Accept":"application/octet-stream",
                             "User-Agent":"Pack-exact-input-rebuild/1.0"})
    with op.open(req,timeout=90 if runtime else 45) as response:
        end=urlsplit(response.url)
        require(response.status==200 and response.headers.get("Content-Encoding","identity")=="identity","UNEXPECTED_RESPONSE")
        require(response.url==url or (runtime and end.scheme=="https" and end.netloc in ALLOWED_RELEASE_CDNS),
                "UNAPPROVED_FINAL_URL")
        data=response.read(limit+1)
    require(0<len(data)<=limit,"OVERSIZED_OR_EMPTY_PAYLOAD")
    return data


def matches(pin, data):
    name,package,version,size,digest,url=pin
    require(len(data)==size and hashlib.sha256(data).hexdigest()==digest,"WHEEL_BYTES_"+name)
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        require(z.testzip() is None,"WHEEL_CRC")
        paths=[n for n in z.namelist() if re.fullmatch(r"[^/]+\.dist-info/METADATA",n)]
        require(len(paths)==1,"WHEEL_METADATA_PATH")
        info=email.message_from_bytes(z.read(paths[0]))
        norm=lambda n:re.sub(r"[-_.]+","-",n).lower()
        require(norm(info["Name"])==norm(package) and info["Version"]==version,"WHEEL_IDENTITY")


def acquire_all():
    identities()
    lock,pins=pin_inputs()
    require(not os.path.lexists(INPUTS),"INPUT_PATH_EXISTS")
    INPUTS.mkdir(mode=0o700)
    def one(pin):
        payload=acquire(pin[-1],pin[3])
        matches(pin,payload)
        return pin[0],payload
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        wheels=dict(pool.map(one,pins))
    require(len(wheels)==62,"WHEEL_COUNT")
    with zipfile.ZipFile(INPUTS/"wheelhouse.zip","x",compression=zipfile.ZIP_STORED,allowZip64=False) as z:
        for name,data in sorted(wheels.items()):
            entry=zipfile.ZipInfo(name,date_time=(1980,1,1,0,0,0))
            entry.create_system=3
            entry.external_attr=0o100644<<16
            z.writestr(entry,data)
    require(sha(INPUTS/"wheelhouse.zip")==WHEELHOUSE_SHA,"REBUILT_WHEELHOUSE_SHA")
    (INPUTS/"requirements-trial.lock").write_bytes(lock)
    rt=acquire(RUNTIME_URL,build.RUNTIME_LIMIT,runtime=True)
    require(hashlib.sha256(rt).hexdigest()==build.RUNTIME_SHA,"RUNTIME_ARCHIVE_SHA")
    (INPUTS/RUNTIME_NAME).write_bytes(rt)
    for f in INPUTS.iterdir():
        f.chmod(0o400)
    verify_acquired()
    print("PUBLIC_INPUT_EXACT_BYTES_PASS wheels=62 original_artifacts_read=0 runtime=1",flush=True)


def verify_acquired():
    lock,pins=pin_inputs()
    expected={"requirements-trial.lock","wheelhouse.zip",RUNTIME_NAME}
    require({p.name for p in INPUTS.iterdir()}==expected and
            all(p.is_file() and not p.is_symlink() and p.stat().st_nlink==1 for p in INPUTS.iterdir()),
            "INPUT_FILE_SET")
    require((INPUTS/"requirements-trial.lock").read_bytes()==lock and sha(INPUTS/"wheelhouse.zip")==WHEELHOUSE_SHA
            and sha(INPUTS/RUNTIME_NAME)==build.RUNTIME_SHA,"VERIFIED_INPUTS_CHANGED")
    with zipfile.ZipFile(INPUTS/"wheelhouse.zip") as z:
        require(z.namelist()==[p[0] for p in pins] and z.testzip() is None,"WHEELHOUSE_ENTRIES")
        for pin in pins:
            matches(pin,z.read(pin[0]))


def preloaded(port):
    require(platform.system()=="Darwin" and platform.machine()=="arm64" and sys.version_info[:2]==(3,12),
            "WRONG_PRIME_PLATFORM")
    # A real parent listener remains bound; blocked connect must be a policy error, not absence of traffic.
    with socket.socket() as probe:
        try:
            probe.connect(("127.0.0.1", int(port)))
        except OSError as error:
            require(error.errno in (errno.EPERM, errno.EACCES),"FENCE_CANARY_NOT_DENIED")
        else:
            raise ValueError("PRIME_NETWORK_ALLOWED")
    identities()
    verify_acquired()
    require(not os.path.lexists(ROOT.parent),"PRIME_PATH_EXISTS")
    ROOT.parent.mkdir(mode=0o700)
    ROOT.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix=".pack-prime-",dir=ROOT.parent) as temp:
        work=Path(temp)
        rt=build.unpack_runtime(build.runtime_bytes(INPUTS/RUNTIME_NAME),work)
        launcher=runpy.run_path(str(O/"app/trial-launch.py"))
        # This entire process and child pip already inherit the outer verified network-deny fence.
        count=build.preload(work,rt,INPUTS,launcher["extract_wheels"],())
        require(count==62,"PRIME_PIN_COUNT")
        # macOS denies reparenting a non-writable directory. As in the verified
        # bootstrap, place the runtime in its permanent parent, then seal it.
        rt=rt.rename(PRIME)
        build.seal(rt)
    print("PRIME_RUNTIME_PASS outbound=denied packages=62 no_external_fallback=1",flush=True)


def prime_isolated():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1",0))
        listener.listen(1)
        subprocess.run(["/usr/bin/sandbox-exec","-p",build.LOCAL_PROFILE,sys.executable,"-I","-B",
                        str(Path(__file__).resolve()),"prime-worker",W,str(listener.getsockname()[1])],check=True,timeout=240)


def make_entry():
    template=(O/"installer/Start-Pack-Candidate.command.in").read_text(encoding="utf-8")
    require(template.count("@INVENTORY@")==template.count("@DIGEST@")==1,"ENTRY_TEMPLATE")
    value=build.fingerprint(ROOT)
    require(re.fullmatch(r"[a-f0-9]{64}",value),"ENTRY_FINGERPRINT")
    entry=ROOT/build.COMMAND
    entry.write_text(template.replace("@INVENTORY@",build.INVENTORY).replace("@DIGEST@",value),encoding="utf-8")
    entry.chmod(0o755)
    subprocess.run(["/bin/bash","-n",entry],check=True)


def assemble():
    identities()
    require(all(p.is_dir() and not p.is_symlink() and p.stat().st_uid==os.getuid()
                for p in (ROOT.parent,ROOT,PRIME)) and
            set(ROOT.iterdir())=={PRIME} and (PRIME.stat().st_mode & 0o222)==0,"PRIME_MISSING_OR_UNSEALED")
    verify_acquired()
    (ROOT/"Hub").mkdir(mode=0o700)
    require(P.stat().st_uid==os.getuid() and O.stat().st_uid==os.getuid(),"UNOWNED_CHECKOUT")
    shutil.copyfile(O/"app/trial-launch.py", ROOT/"trial-launch.py")
    for rel in ("wheelhouse.zip","requirements-trial.lock"):
        shutil.copyfile(INPUTS/rel,ROOT/"Hub"/rel)
    make_entry()
    for rel in sorted(HUB):
        origin = "hub/" + Path(rel).name
        require(git(P,"hash-object",origin)==git(P,"rev-parse",PRODUCT+":"+origin), "HUB_SOURCE_CONTENT")
        shutil.copyfile(P / origin, ROOT / rel)
    require((ROOT/PRESENCE_PATH).read_bytes()==(P/"hub/workspace_presence.py").read_bytes(),"PACKAGED_PRESENCE_BLOB")
    shutil.copyfile(P/"app/trial-upgrade.py", ROOT/"trial-upgrade.py")
    (ROOT/"Hub/SOURCE-REVISION").write_text(PRODUCT+"\n", encoding="ascii")
    with (ARCH_APP/"Contents/Info.plist").open("rb") as f:
        info=plistlib.load(f)
    exe=ARCH_APP/"Contents/MacOS/PackApp"
    require(info["CFBundleIdentifier"]=="com.cyou.pack.trial" and info["PackTrialRevision"]==PRODUCT and
            info.get("CFBundleExecutable")=="PackApp", "NEW_APP_REVISION")
    # Ad-hoc bundle signing may add or change the LC_CODE_SIGNATURE payload.
    # Compare the compiler's UUID and actual machine-code section rather than insisting on identical signing bytes.
    def text_section(path):
        h=hashlib.sha256()
        with subprocess.Popen(["/usr/bin/otool","-s","__TEXT","__text",path],stdout=subprocess.PIPE) as proc:
            require(proc.stdout.readline().rstrip().endswith(b":"),"MACHO_HEADER")
            count=0
            for line in proc.stdout:
                h.update(line)
                count+=1
            require(proc.wait()==0 and count>10,"MACHO_TEXT_SECTION")
        return h.hexdigest()
    uuid=lambda p:subprocess.check_output(["/usr/bin/dwarfdump","--uuid",p]).split()[1:3]
    require(uuid(SRC_BIN)==uuid(exe) and text_section(SRC_BIN)==text_section(exe), "COMPILED_NATIVE_MISMATCH")
    require(subprocess.check_output(["/usr/bin/lipo","-archs",exe]).strip()==b"arm64","NEW_BINARY_ARCH")
    subprocess.run(["/usr/bin/codesign","--verify","--deep","--strict",ARCH_APP],check=True)
    ditto("-c","-k","--norsrc","--keepParent",ARCH_APP,ROOT/"Pack.app.zip")
    with zipfile.ZipFile(ROOT/"Pack.app.zip") as z:
        require(hashlib.sha256(z.read("Pack.app/Contents/MacOS/PackApp")).hexdigest()==sha(exe),"ZIP_BINARY")
    source = ("Private CI build only. Not signed for distribution, notarized or released.\n"
              "App + Hub product source: "+PRODUCT+"\n"
              "Integrated source tree: 9bd3b17dd42923838131e91d4b2f063c935a4f9d\n"
              "Product lineage: 43db integrated base 43db88e446690c478b0c7c0441d849d65429dc5f; reviewed local presence display expiry child; 0110 baseline.\n"
              "Packaged local presence Git blob: bece52ff507426268f9e539a4ccf88c8b4e9e020\n"
              "Test provenance: original media assertions plus byte-identical verified history race fixture.\n"
              
              "Self-contained launcher and sealed runtime bootstrap: "+BOOT+"\n"
              "62 exact wheels and lock independently rebuilt from official PyPI. No earlier package was read.\n"
              "Input verification does not transfer any prior acceptance result to this build.\n")
    (ROOT/"SOURCE.txt").write_text(source, encoding="ascii")
    (ROOT/"INTERNAL-CANDIDATE.txt").write_text(source, encoding="ascii")
    (ROOT/"ACCEPTANCE.md").write_text("Internal revalidation only. Launch via Start-Pack-Trial.command in a new directory. No migration, real-account, Finder, device or distributable-signing acceptance is implied.\n", encoding="ascii")
    shas={rel:sha(ROOT/rel) for rel in sorted(build.trial.FILES)}
    (ROOT/"SHA256SUMS").write_text("".join(v+"  "+k+"\n" for k,v in shas.items()), encoding="ascii")
    runpy.run_path(str(ROOT/"trial-launch.py"))["verify_manifest"](ROOT)
    rows,digest=inventory(ROOT,"new-candidate")
    require(set(k for k in rows if not k.startswith("PythonRuntime/")) ==
            (set(build.trial.FILES)|{".","Hub","PythonRuntime","INTERNAL-CANDIDATE.txt","SHA256SUMS"}),"KIT_MEMBER_SET")
    meta={"product":PRODUCT,"product_tree":"9bd3b17dd42923838131e91d4b2f063c935a4f9d","bootstrap":BOOT,"official_wheels":62,"prior_artifacts_read":0,
          "wheel_source_manifest":PINS_SHA,"runtime_archive":build.RUNTIME_SHA,"content_tree":digest,
          "app_binary":sha(exe),"app_zip":shas["Pack.app.zip"],"hub":shas["Hub/hub.py"],
          "presence_module":shas[PRESENCE_PATH],"presence_git_blob":PRESENCE_BLOB,
          "dependency_lock":shas["Hub/requirements-trial.lock"],"wheelhouse":shas["Hub/wheelhouse.zip"]}
    (W/"candidate.json").write_text(json.dumps(meta,sort_keys=True))
    print("NEW_PRODUCT_AND_BOOTSTRAP_VERIFIED",json.dumps(meta,sort_keys=True),flush=True)


def relocate():
    identities()
    meta=json.loads((W/"candidate.json").read_text())
    rows,digest=inventory(ROOT,"before-zip")
    require(digest==meta["content_tree"], "PRE_ZIP_TREE")
    ditto("-c","-k","--sequesterRsrc","--keepParent",ROOT,ZIP)
    inspect_zip(ZIP,ROOT.name,rows)
    ROOT.rename(ROOT.with_name("retired-build-tree"))
    unpack=W/"unpack"
    ditto("-x","-k",ZIP,unpack)
    MOVED.parent.mkdir(mode=0o700)
    (unpack/ROOT.name).rename(MOVED)
    require(not os.path.lexists(ROOT),"OLD_PATH_ACTIVE")
    _,other=inventory(MOVED,"after-extraction-and-relocation",rows)
    require(other==digest,"POST_ZIP_TREE")
    check=doctor.run_fenced(MOVED,"new-product-entry",[MOVED/doctor.ENTRY,"--check"])
    require(check.returncode==0 and check.stdout.splitlines()==["试用包校验通过。"] and not check.stderr,"NEW_ENTRY_CHECK")
    print("NEW_ZIP_ENTRY_CHECK_PASS sha256="+sha(ZIP)+" bytes="+str(ZIP.stat().st_size),flush=True)
    require(inventory(MOVED,"post-check",rows)[1]==digest,"POST_CHECK_TREE")
    print("NEW_PRODUCT_ENTRY_PASS strict_packaging_scope=1",flush=True)


if sys.argv[1]=="fetch":
    acquire_all()
elif sys.argv[1]=="prime":
    prime_isolated()
elif sys.argv[1]=="prime-worker":
    preloaded(sys.argv[3])
elif sys.argv[1]=="assemble":
    assemble()
elif sys.argv[1]=="relocate":
    relocate()
else:
    raise SystemExit("invalid stage")
