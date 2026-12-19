"""Join an independently rebuilt 0110 trial App/Hub and verified internal bootstrap; never publish."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess
import sys
import zipfile

P = Path("product").resolve(strict=True)
O = Path("bootstrap").resolve(strict=True)
W = Path(sys.argv[2]).resolve(strict=True)
sys.path.insert(0, str(O / ".github/scripts"))
import pack_integrated_candidate as old
from pack_candidate_zip import build, doctor, ditto, inspect_zip, inventory, require, sha

PRODUCT = "0110cdce186495bf8d141f1d40155e7058cb8abe"
BOOT = "885ec1a54739949656630ad5f9e0ed8a8b22a0fa"
DONOR = W / "离线 构建一" / "Pack 内测"
ROOT = W / "current" / "Pack 试用"
MOVED = W / "relocated" / "已搬迁 Pack 试用"
ZIP = W / "Pack-0110-internal.zip"
ARCH_APP = W / "fresh" / "Pack.app"
SRC_BIN = P / "app/.build/debug/PackApp"
FIXED = {"trial-launch.py", "Start-Pack-Trial.command", "Hub/wheelhouse.zip", "Hub/requirements-trial.lock"}
HUB = {str(p) for p in build.trial.FILES if p.startswith("Hub/") and p.endswith(".py")}


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args]).strip().decode("ascii")


def identities():
    require(git(P,"rev-parse","HEAD") == PRODUCT and git(O,"rev-parse","HEAD") == BOOT, "SOURCE_REF")
    # Build products under .build are untracked; no tracked changes allowed.
    for repo in [P, O]:
        subprocess.run(["git","-C",repo,"diff","--quiet","HEAD","--"],check=True)
    require(git(P,"rev-parse","HEAD:app/Sources") == "c9fa2722cceade42dc4787f59219134bde8195b2", "SWIFT_SOURCE")
    require(git(P,"rev-parse","HEAD:hub/hub.py") == "5c82d99a81109e03dec3ac74934b9f8241f879d7", "HUB_SOURCE")


def assemble():
    identities()
    require(not os.path.lexists(ROOT.parent), "NEW_DEST_REQUIRED")
    ROOT.parent.mkdir(mode=0o700)
    ROOT.mkdir(mode=0o700)
    (ROOT/"Hub").mkdir(mode=0o700)
    # The original builder independently verifies the old outer/inner artifact and pinned runtime;
    # only this fixed bootstrap/dependency allowlist is carried, never the old product or its docs.
    donor_rows, donor_id = inventory(DONOR, "donor-identity")
    require(donor_id == old.TREE, "NOT_9137")
    for rel in sorted(FIXED):
        shutil.copy2(DONOR / rel, ROOT / rel)
    shutil.copytree(DONOR/"PythonRuntime", ROOT/"PythonRuntime", symlinks=True, copy_function=shutil.copy2)
    for rel in sorted(HUB):
        origin = "hub/" + Path(rel).name
        require(git(P,"hash-object",origin)==git(P,"rev-parse",PRODUCT+":"+origin), "HUB_SOURCE_CONTENT")
        shutil.copyfile(P / origin, ROOT / rel)
    require(sha(ROOT/"Hub/hub.py") != sha(DONOR/"Hub/hub.py"), "OLD_HUB")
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
    require(sha(ROOT/"Pack.app.zip")!=sha(DONOR/"Pack.app.zip"), "OLD_APP_ZIP")
    with zipfile.ZipFile(ROOT/"Pack.app.zip") as z:
        require(hashlib.sha256(z.read("Pack.app/Contents/MacOS/PackApp")).hexdigest()==sha(exe),"ZIP_BINARY")
    source = ("Private CI build only. Not signed for distribution, notarized or released.\n"
              "App + Hub product source: "+PRODUCT+"\n"
              "Self-contained launcher and sealed runtime bootstrap: "+BOOT+"\n"
              "Only dependency wheelhouse/lock reused from original verified trial artifact 17214277869.\n"
              "Input verification does not transfer any prior acceptance result to this build.\n")
    (ROOT/"SOURCE.txt").write_text(source, encoding="ascii")
    (ROOT/"INTERNAL-CANDIDATE.txt").write_text(source, encoding="ascii")
    (ROOT/"ACCEPTANCE.md").write_text("Internal revalidation only. Launch via Start-Pack-Trial.command in a new directory. No migration, real-account, Finder, device or distributable-signing acceptance is implied.\n", encoding="ascii")
    shas={rel:sha(ROOT/rel) for rel in sorted(build.trial.FILES)}
    (ROOT/"SHA256SUMS").write_text("".join(v+"  "+k+"\n" for k,v in shas.items()), encoding="ascii")
    runpy.run_path(str(ROOT/"trial-launch.py"))["verify_manifest"](ROOT)
    rows,digest=inventory(ROOT,"new-candidate")
    protected=lambda k:k=="PythonRuntime" or k.startswith("PythonRuntime/") or k in FIXED
    require({k:v for k,v in rows.items() if protected(k)}=={k:v for k,v in donor_rows.items() if protected(k)},"BOOTSTRAP_OR_RUNTIME_DRIFT")
    require(digest!=donor_id,"CANDIDATE_NOT_REBUILT")
    meta={"product":PRODUCT,"bootstrap":BOOT,"donor_tree":donor_id,"content_tree":digest,
          "app_binary":sha(exe),"app_zip":shas["Pack.app.zip"],"hub":shas["Hub/hub.py"],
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
    doctor.main(MOVED)
    require(inventory(MOVED,"post-doctor",rows)[1]==digest,"POST_DOCTOR_TREE")
    print("NEW_PRODUCT_ENTRY_AND_DOCTOR_PASS",flush=True)


if sys.argv[1]=="assemble":
    assemble()
elif sys.argv[1]=="relocate":
    relocate()
else:
    raise SystemExit("invalid stage")
