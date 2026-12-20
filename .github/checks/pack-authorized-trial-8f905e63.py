"""Stage only the owner-approved temporary 8f905e63 trial and detached source notices."""
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import stat
import sys
import tempfile
import zipfile

PRODUCT="8f905e63e69e2cd5796ca59342d9cb79e01a4d13"
PRODUCT_TREE="1a5a695e16420abe7fa2b3dfb50b75991f82e1e7"
NOTICE_PLAN_SHA="745c608140880d6e2e7991516c47dc4d282c64c40395cfb72d7b3c1b1776f690"
KIT_NAME="Pack-8f905e63-AppleSilicon-Internal-Trial.zip"
NOTICE_NAME="Pack-8f905e63-Third-Party-Notice-Evidence.zip"
README_NAME="READ-ME-FIRST.txt"
SUM_NAME="SHA256SUMS"
DELIVER={KIT_NAME,NOTICE_NAME,README_NAME,SUM_NAME}
SCOPE_REFERENCE="Owner-approved temporary Actions trial only; not a formal release or legal clearance."


def require(ok,label):
    if not ok:
        raise ValueError(label)


def sha_file(path):
    with path.open("rb") as src:
        return hashlib.file_digest(src,"sha256").hexdigest()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def canonical(data):
    return (json.dumps(data,sort_keys=True,separators=(",",":"),ensure_ascii=True)+"\n").encode("ascii")


def stamps(path):
    st=path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_nlink==1 and st.st_uid==os.getuid(),"UNOWNED_OUTPUT")
    return {"inode":st.st_ino,"size":st.st_size,"mode":stat.S_IMODE(st.st_mode),
            "mtime_ns":st.st_mtime_ns,"ctime_ns":st.st_ctime_ns,"sha256":sha_file(path)}


def zip_entries(z):
    names=set()
    files=set()
    for info in z.infolist():
        n=info.filename
        p=n.removesuffix("/")
        require(n==info.orig_filename and "\\" not in p and
                not {"",".",".."}.intersection(p.split("/")) and p.casefold() not in names and
                not info.flag_bits&1,"AMBIGUOUS_ZIP_ENTRY")
        names.add(p.casefold())
        if not info.is_dir():
            files.add(n)
    require(z.testzip() is None,"ZIP_CRC")
    return files


def check_apparent_contents(app):
    mandatory={"Pack.app/Contents/Info.plist","Pack.app/Contents/MacOS/PackApp",
      "Pack.app/Contents/Resources/avatars/dispatcher.webp","Pack.app/Contents/Resources/avatars/absent.webp",
      "Pack.app/Contents/Resources/mark.png","Pack.app/Contents/Resources/freefall-preview.py",
      "Pack.app/Contents/_CodeSignature/CodeResources"}
    optional={"Pack.app/Contents/Resources/AppIcon.icns"}
    with zipfile.ZipFile(io.BytesIO(app),metadata_encoding="utf-8") as z:
        members=zip_entries(z)
        require(mandatory<=members<=mandatory|optional,"PACK_APP_ALLOWLIST")
        require(all(stat.S_ISREG(z.getinfo(n).external_attr >> 16) for n in members),"PACK_APP_NOT_REGULAR")
        info=plistlib.loads(z.read("Pack.app/Contents/Info.plist"))
        require(info.get("CFBundleIdentifier")=="com.cyou.pack.trial" and
                info.get("PackTrialRevision")==PRODUCT and info.get("LSMinimumSystemVersion")=="14.0",
                "PACK_APP_IDENTITY")
        return sha(z.read("Pack.app/Contents/MacOS/PackApp"))


def check_kit(work,bootstrap):
    sys.path.insert(0,str(bootstrap/".github/scripts"))
    from pack_candidate_zip import inventory,build
    tree=work/"relocated"/"已搬迁 Pack 试用"
    candidate=work/"Pack-8f905e63-internal.zip"
    facts=json.loads((work/"candidate.json").read_text())
    require(facts["product"]==PRODUCT and facts["product_tree"]==PRODUCT_TREE and
            facts["official_wheels"]==62 and facts["prior_artifacts_read"]==0,"PACKAGE_SOURCE")
    rows,key=inventory(tree,"approved-delivery-input")
    require(key==facts["content_tree"],"PACKAGE_TREE")
    disallowed = {".git", ".github", ".env", ".ssh", ".aws", ".netrc", ".npmrc",
                  ".pypirc", ".pack", "pack-trial", ".trial-runtime", ".dispatcher_token",
                  "pack.db", "pack.db-wal", "pack.db-shm", "cookies", "login data"}
    for name in rows:
        require(all(part.casefold() not in disallowed and not part.casefold().startswith(".env.")
                    for part in Path(name).parts), "PRIVATE_STATE_NAME")
    actual_inventory={p for p in rows if not p.startswith("PythonRuntime/")}
    exact_top=set(build.trial.FILES)|{".","Hub","PythonRuntime","INTERNAL-CANDIDATE.txt","SHA256SUMS"}
    require(actual_inventory==exact_top,"NO_USER_STATE_OUTER_ALLOWLIST")
    allowed={}
    for p,(mode,digest) in rows.items():
        if not stat.S_ISDIR(mode):
            allowed["Pack 试用/"+p]=(mode,digest)
    with zipfile.ZipFile(candidate,metadata_encoding="utf-8") as z:
        members=zip_entries(z)
        require(members==set(allowed),"EXACT_KIT_ZIP_MEMBER_SET")
        for info in z.infolist():
            if info.is_dir():
                key=info.filename.removesuffix("/")
                require(key=="Pack 试用" or
                        (key.startswith("Pack 试用/") and key.removeprefix("Pack 试用/") in rows
                         and stat.S_ISDIR(rows[key.removeprefix("Pack 试用/")][0])),"EXTRA_KIT_ZIP_DIR")
                continue
            mode,digest=allowed[info.filename]
            require((info.external_attr >> 16)==mode,"ZIP_FILE_PERMISSION_DRIFT")
            with z.open(info) as f:
                equal=hashlib.file_digest(f,"sha256").hexdigest()==digest if stat.S_ISREG(mode) \
                      else (stat.S_ISLNK(mode) and f.read()==os.fsencode(digest))
            require(equal,"ZIP_FILE_CONTENT_DRIFT")
        require(check_apparent_contents(z.read("Pack 试用/Pack.app.zip"))==facts["app_binary"],"PACK_APP_BINARY")
        require(z.read("Pack 试用/Hub/SOURCE-REVISION")==PRODUCT.encode()+b"\n","HUB_REVISION")
    return candidate,facts


def notice_sources(work,gate,sidecar,licensed,syn):
    plan=runpy.run_path(str(sidecar/".github/checks/pack-detached-notice-plan.py"))
    src=work/"approved-notice-input"
    src.mkdir(mode=0o700)
    # Only official exact inputs; no original Actions kit/artifact or repo account is read.
    plan["acquire"](src,gate)
    return src


def make_notices(stage,src,kit_stamp,facts,gate,sidecar,licensed,syn):
    plan=runpy.run_path(str(sidecar/".github/checks/pack-detached-notice-plan.py"))
    guards=runpy.run_path(str(syn/"installer/test_synthetic_notice_envelope.py"))
    rows,blobs,extra=plan["source_plan"](src,gate,licensed)
    require(sha(canonical(rows))==NOTICE_PLAN_SHA and len(rows)==15
            and sum(r["kind"]=="astral-full-source-declaration" for r in rows)==14
            and sum(r["kind"]=="fastmcp-upstream-source-only" for r in rows)==1,
            "PINNED_DETACHED_PLAN")
    require(len(extra)==1 and extra[0]["name"]=="pip" and extra[0]["version"]=="26.3.1",
            "EMBEDDED_TOOL_METADATA")
    manifest={"schema":"pack-detached-notice-evidence-v1","product":PRODUCT,"product_tree":PRODUCT_TREE,
              "candidate":{"filename":KIT_NAME,"sha256":kit_stamp["sha256"],"bytes":kit_stamp["size"],
                           "content_tree_sha256":facts["content_tree"],"opaque_bytes_verified":True},
              "source_inputs":{"astral_full_sha256":plan["FULL_SHA"],"astral_install_only_sha256":plan["INSTALL_SHA"],
                               "wheel_pin_manifest_sha256":plan["PIN_MANIFEST_SHA"],
                               "independent_notice_plan_sha256":NOTICE_PLAN_SHA},
              "runtime_extra_metadata":extra,"notices":rows,
              "fastmcp_slim_source_only":{"embedded_in_wheel":False,"build_provenance_verified":False,
                                           "pinned_upstream_notice_paths_found":[]},
              "distribution_approved":False,"scope":SCOPE_REFERENCE}
    with tempfile.TemporaryDirectory(prefix="detached-sidecar-",dir=stage.parent) as tmp:
        root=Path(tmp)/"sidecar"
        files=root/"notices"
        files.mkdir(parents=True,mode=0o700)
        (root/"manifest.json").write_bytes(canonical(manifest))
        for name,blob in blobs.items(): (files/name).write_bytes(blob)
        plan["verify_sidecar"](root,manifest,guards)
        with zipfile.ZipFile(stage/NOTICE_NAME,"x",compression=zipfile.ZIP_STORED,allowZip64=False) as z:
            z.write(root/"manifest.json","manifest.json")
            for name in sorted(blobs): z.write(files/name,f"notices/{name}")
        with zipfile.ZipFile(stage/NOTICE_NAME,metadata_encoding="utf-8") as z:
            require(zip_entries(z)=={"manifest.json",*("notices/"+n for n in blobs)}
                    and z.read("manifest.json")==canonical(manifest),"DETACHED_SIDECAR_ZIP_SET")
            require(all(sha(z.read(n["path"]))==n["sha256"] for n in rows),"DETACHED_SIDECAR_BYTES")
        plan["verify_sidecar"](root,manifest,guards)
    print("TEMPORARY_TRIAL_DETACHED_NOTICE_PASS count=15 origin_reverified=1 opaque_kit_hash_bound=1 "
          "release_or_legal_clearance=0",flush=True)


def build_stage(work,gate,bootstrap,sidecar,licensed,syn):
    candidate,facts=check_kit(work,bootstrap)
    before=stamps(candidate)
    stage=work/"public-trial-only"
    stage.mkdir(mode=0o700)
    shutil.copyfile(candidate,stage/KIT_NAME)
    out=stamps(stage/KIT_NAME)
    require((out["size"],out["sha256"])==(before["size"],before["sha256"]),"OPAQUE_COPY_NOT_EXACT")
    make_notices(stage,work/"approved-notice-input",out,facts,gate,sidecar,licensed,syn)
    text="""Pack 8f905e63 内测试用（含公开扩展目录限流修复） · Apple 芯片 Mac / macOS 14 或更新版本

这是临时内测下载，不是正式发布。App 仅使用临时本地签名，未公证。
请解压 Pack-8f905e63-AppleSilicon-Internal-Trial.zip 到一个全新目录，
在解压的新目录中双击 Start-Pack-Trial.command。包已包含运行时，不用另装 Python。
不要覆盖旧工作区；本试用包不支持迁移与回滚已有工作区。
如果 macOS 拒绝启动，请停止并保留提示；不要关闭或绕过系统保护。
此包不包含账号、工作区、凭据或个人配置。此版本的真实 Finder、扩展目录限流画面和账号验收未完成。
旁边的独立 ZIP 保留 14 份 Astral 上游声明文本和 1 份单独注明出处的 FastMCP-slim 上游 LICENSE，
文本未加入或修改应用包，FastMCP-slim 的上游文本也不是 wheel 自身的内容。
该附录不是完整发布合规或公证认证。SHA256SUMS 可校验这里的文件。
"""
    (stage/README_NAME).write_text(text,encoding="utf-8")
    (stage/SUM_NAME).write_text("".join(sha_file(stage/x)+"  "+x+"\n"
                                              for x in sorted(DELIVER-{SUM_NAME})),encoding="ascii")
    require(stamps(candidate)==before and set(p.name for p in stage.iterdir())==DELIVER,
            "OPAQUE_KIT_CHANGED_OR_EXTRA_UPLOAD")
    receipt={"product":PRODUCT,"candidate":before,
             "files":{x:stamps(stage/x) for x in sorted(DELIVER)}}
    (work/"delivery-receipt.json").write_bytes(canonical(receipt))
    print("TEMPORARY_TRIAL_STAGE_PASS allowlisted_files=4 read_old_artifact=0 credential_state=0 "
          "opaque_kit_sha256="+out["sha256"]+" kit_bytes="+str(out["size"]),flush=True)


def verify_stage(work):
    stage=work/"public-trial-only"
    r=json.loads((work/"delivery-receipt.json").read_bytes())
    require(r["product"]==PRODUCT and set(r["files"])==DELIVER and not stage.is_symlink()
            and {p.name for p in stage.iterdir()}==DELIVER,"VERIFY_STAGE_SCOPE")
    require(stamps(work/"Pack-8f905e63-internal.zip")==r["candidate"],"VERIFY_OPAQUE_KIT_DRIFT")
    require({x:stamps(stage/x) for x in sorted(DELIVER)}==r["files"],"VERIFY_UPLOAD_DRIFT")
    expected = "".join(r["files"][x]["sha256"]+"  "+x+"\n" for x in sorted(DELIVER-{SUM_NAME}))
    require((stage/SUM_NAME).read_text(encoding="ascii")==expected,"VERIFY_CHECKSUM_MANIFEST")
    return r


if __name__=="__main__":
    os.umask(0o077)
    try:
        verb=sys.argv[1]
        args=tuple(Path(a).resolve(strict=True) for a in sys.argv[2:])
        if verb=="verify":
            r=verify_stage(*args)
            print("TEMPORARY_TRIAL_UPLOAD_INPUT_PASS",r["files"][KIT_NAME]["sha256"],
                  r["files"][NOTICE_NAME]["sha256"],r["files"][KIT_NAME]["size"],flush=True)
        elif verb=="notice-fetch":
            notice_sources(*args)
        elif verb=="stage":
            build_stage(*args)
        else:
            raise ValueError("BAD_COMMAND")
    except Exception as error:
        import traceback
        frame=traceback.extract_tb(error.__traceback__)[-1]
        s=str(error)
        label=s if type(error) is ValueError and s.isupper() and len(s)<100 else type(error).__name__
        print("TEMPORARY_TRIAL_STOP",label,frame.name,frame.lineno,flush=True)
        raise SystemExit(1) from None
