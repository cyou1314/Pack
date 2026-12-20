"""Notice evidence for directly verified Pack 69befa7 wheel/runtime payload, not a release approval."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tarfile
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

PRODUCT="69befa75e3c11c9c2a277ed58888249969b4486d"
BUILD_GATE="c98da32071b6c3c546c8215aa32e014a35469334"
LIC_CODE="6845098357bee2f018823d059351cf6a39b85386"
LOCK_SHA="65cb47735454bb757e1fe0f9e60e526b4cbb67a2813ec1622e11410c2eb3032f"
WHEELS_SHA="893dc3c5941ea318e141d7cb5a45586dae9a6284a877ad7b24d799797f450187"
INSTALL_SHA="8f49cf65aeaf5f9e412ba809c8fd298bdd062e51995dcbe68fc566d70495ead4"
FULL_SHA="048c169011966390a1532ff083434b22a8e2fbbf8d70d8a315f4ed1b65152ba2"
FULL_URL=("https://github.com/astral-sh/python-build-standalone/releases/download/20261215/"
          "cpython-3.12.16%2B20261215-aarch64-apple-darwin-pgo%2Blto-full.tar.zst")
GITHUB_ASSET_HOSTS={"release-assets.githubusercontent.com","objects.githubusercontent.com"}


def require(ok,key):
    if not ok:
        raise RuntimeError(key)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def sha_file(path):
    with path.open("rb") as src:
        return hashlib.file_digest(src,"sha256").hexdigest()


class ApprovedAssetRedirect(HTTPRedirectHandler):
    def redirect_request(self,req,fp,code,msg,headers,newurl):
        u=urlsplit(newurl)
        require(u.scheme=="https" and u.netloc in GITHUB_ASSET_HOSTS and not u.fragment,
                "ASTRAL_REDIRECT_REFUSED")
        return super().redirect_request(req,fp,code,msg,headers,newurl)


def fetch_full(work):
    cap=64*1024*1024
    opener=build_opener(ApprovedAssetRedirect)
    with opener.open(Request(FULL_URL,headers={"Accept-Encoding":"identity",
                                               "User-Agent":"Pack-pinned-notice-declarations/1.0"}),
                     timeout=100) as stream:
        final=urlsplit(stream.url)
        require(stream.status==200 and final.scheme=="https" and
                (stream.url==FULL_URL or final.netloc in GITHUB_ASSET_HOSTS),"UNEXPECTED_ASTRAL_RESPONSE")
        data=stream.read(cap+1)
    require(0<len(data)<=cap and sha(data)==FULL_SHA,"ASTRAL_FULL_IDENTITY")
    p=work/"full-build-declarations.tar.zst"
    with p.open("xb") as f:
        f.write(data)
    p.chmod(0o400)
    print("PINNED_FULL_RUNTIME_DECLARATIONS_FETCHED evidence_source_only=1",flush=True)


def relative_file(root, rel):
    p=Path(rel)
    require(not p.is_absolute() and p.parts and ".." not in p.parts,"UNSAFE_LOCAL_NOTICE_PATH")
    f=root/p
    # Intermediate symlinks are not authoritative paths within the payload.
    require(f.parent.resolve(strict=False).is_relative_to(root),"NOTICE_PARENT_ESCAPE")
    return f


def candidate_runtime_state(runtime):
    rows={}
    for p in sorted(runtime.rglob("*")):
        rel=p.relative_to(runtime).as_posix()
        t=p.lstat()
        mode=stat.S_IMODE(t.st_mode)
        if p.is_symlink():
            val=os.readlink(p)
            require(not Path(val).is_absolute() and p.resolve(strict=True).is_relative_to(runtime),
                    "RUNTIME_LINK_ESCAPE")
        elif p.is_file():
            require(mode&0o222==0,"WRITABLE_RUNTIME_FILE")
            val=sha_file(p)
        elif p.is_dir():
            require(mode&0o222==0,"WRITABLE_RUNTIME_DIR")
            val=None
        else:
            raise RuntimeError("RUNTIME_UNEXPECTED_FILE_TYPE")
        rows[rel]=(t.st_mode,val)
    return rows


def native_files_from_install(installed,runtime,state):
    require(len(installed)==1762,"UNEXPECTED_NATIVE_INPUT_COUNT")
    for name,(kind,mode,payload) in installed.items():
        p=relative_file(runtime,name)
        require(name in state,"INSTALLED_NATIVE_INPUT_MISSING")
        actual_mode,actual=state[name]
        if kind==tarfile.SYMTYPE:
            require(stat.S_ISLNK(actual_mode) and actual==payload,"INSTALLED_NATIVE_LINK_DIFFERS")
        elif kind==tarfile.LNKTYPE:
            target=payload.removeprefix("python/")
            original=relative_file(runtime,target)
            require(p.is_file() and not p.is_symlink() and p.samefile(original),"INSTALLED_NATIVE_HARDLINK_DIFFERS")
        else:
            require(stat.S_ISREG(actual_mode) and actual==payload and
                    stat.S_IMODE(actual_mode)==(mode & ~0o222),"INSTALLED_NATIVE_BYTES_OR_MODE_DIFFERS")


def install_notice_matches(hub_wheels,site,lic):
    from email import policy
    from email.parser import BytesHeaderParser
    parsed={}
    for dist in sorted(site.glob("*.dist-info")):
        require(dist.is_dir() and not dist.is_symlink(),"INVALID_INSTALLED_DIST_INFO")
        metadata=(dist/"METADATA")
        require(metadata.is_file() and not metadata.is_symlink(),"MISSING_INSTALLED_METADATA")
        data=metadata.read_bytes()
        headers=BytesHeaderParser(policy=policy.default).parsebytes(data)
        name=lic.canonical(headers["Name"])
        require(name not in parsed and re.fullmatch(r"[a-z0-9-]+",name),"INVALID_INSTALLED_NAME")
        parsed[name]=(headers["Version"],sha(data),dist)
    require(len(hub_wheels)==62,"HUB_WHEEL_COUNT")
    rows={}
    for wheel in hub_wheels:
        name=wheel["name"]
        observed=parsed.get(name)
        require(observed is not None and observed[:2]==(wheel["version"],wheel["metadata_sha256"]),
                "INSTALLED_PYTHON_PACKAGE_IDENTITY_CHANGED")
        dist=observed[2]
        found_in_dist=[]
        for p in sorted(dist.rglob("*")):
            rel=p.relative_to(site).as_posix()
            if p.is_file() and not p.is_symlink() and lic.notice(rel) and p.stat().st_size:
                found_in_dist.append({"path":rel,"sha256":sha_file(p)})
        evidence=[]
        for item in wheel["files"]:
            # pip flattens these standard wheel data buckets into site-packages.
            src=item["path"]
            parts=src.split("/")
            name2="/".join(parts[2:]) if (
                len(parts)>2 and parts[0].endswith(".data") and parts[1] in ("purelib","platlib")) else src
            if parts[0].endswith(".data") and (len(parts)<3 or parts[1] not in ("purelib","platlib")):
                evidence.append({"wheel_path":src,"status":"unmapped_wheel_data"})
                continue
            p=relative_file(site,name2)
            if not p.is_file() or p.is_symlink():
                status="not_at_expected_install_path"
            else:
                status="exact" if sha_file(p)==item["sha256"] else "installed_notice_bytes_differ"
            evidence.append({"wheel_path":src,"installed_path":name2,"status":status})
        rows[name]={"version":wheel["version"],"wheel_issues":wheel["unverified"],"wheel_embedded_files":wheel["files"],
                    "installed_notice_evidence":evidence,"installed_dist_info_notice_files":found_in_dist}
    extras=set(parsed)-set(rows)
    return rows,sorted(extras)


def audit_payload(work,lic_root):
    sys.path.insert(0,str(lic_root/"installer"))
    import trial_license_inventory as lic
    from verify_trial_artifact import sha as old_sha
    require(lic.FULL_SHA==FULL_SHA and lic.build.RUNTIME_SHA==INSTALL_SHA and old_sha(b"test")==sha(b"test"),
            "PINNED_NOTICE_CHECKER")
    runtime=(work/"current"/"Pack 试用"/"PythonRuntime").resolve(strict=True)
    public=work/"public-inputs"
    # These exact immutable files are copied into the Pack Hub wheelhouse by
    # the verified build script; the runtime here is its actual sealed trial payload subtree.
    bundle=(public/"wheelhouse.zip").read_bytes()
    lock=(public/"requirements-trial.lock").read_bytes()
    install_bytes=(public/"cpython.tar.gz").read_bytes()
    full_bytes=(work/"full-build-declarations.tar.zst").read_bytes()
    require(sha(bundle)==WHEELS_SHA and sha(lock)==LOCK_SHA and sha(install_bytes)==INSTALL_SHA
            and sha(full_bytes)==FULL_SHA,"PAYLOAD_INPUT_IDENTITY")
    before=candidate_runtime_state(runtime)
    materials={}
    wheel_report=lic.wheels(lock,bundle,materials)
    site=(runtime/"lib/python3.12/site-packages").resolve(strict=True)
    require(site==runtime/"lib/python3.12/site-packages","SITE_PATH")
    installed_wheels,extras=install_notice_matches(wheel_report,site,lic)
    installed,native_notices,nested,_=lic.scan(install_bytes,False)
    available,source_notices,_,meta=lic.scan(full_bytes,True)
    native_files_from_install(installed,runtime,before)
    declaration,declared=lic.runtime_info(meta,installed,available,source_notices)
    require(len(declaration["linked_library_declarations"])==15,"UNEXPECTED_NATIVE_DECLARATIONS")
    raw_material_report=lic.evidence(native_notices,[],materials)
    full_material_report=lic.evidence(source_notices,declared,materials)
    for finding in raw_material_report["files"]:
        p=relative_file(runtime,finding["path"])
        require(p.is_file() and not p.is_symlink() and sha_file(p)==finding["sha256"],
                "CANDIDATE_RUNTIME_NOTICE_DIFFERS")
    embedded=[]
    for name,data in sorted(nested.items()):
        p=relative_file(runtime,name)
        require(p.read_bytes()==data,"EMBEDDED_RUNTIME_WHEEL_DIFFERS")
        embedded.append({"location":name,**lic.wheel(p.name,data,materials)})
    require(len(embedded)==1,"UNEXPECTED_EMBEDDED_RUNTIME_WHEELS")
    declared_at_candidate_path={}
    declared_exact_bytes_any_path={}
    actual_file_digests={value for mode,value in before.values() if stat.S_ISREG(mode)}
    for rel in sorted(declared):
        f=relative_file(runtime,rel)
        declared_at_candidate_path[rel]=(f.is_file() and not f.is_symlink() and
                                         rel in source_notices and sha_file(f)==sha(source_notices[rel]))
        declared_exact_bytes_any_path[rel]=(rel in source_notices and sha(source_notices[rel]) in actual_file_digests)
    exact_supplement,_=lic.slim.supplement(wheel_report)
    slim=installed_wheels["fastmcp-slim"]
    require(exact_supplement["embedded_in_wheel"] is False and
            exact_supplement["build_provenance_verified"] is False and
            not slim["wheel_embedded_files"] and not slim["installed_dist_info_notice_files"],
            "FAST_MCP_SLIM_DISTINCTION")
    require(candidate_runtime_state(runtime)==before and sha_file(public/"wheelhouse.zip")==WHEELS_SHA and
            sha_file(public/"requirements-trial.lock")==LOCK_SHA,"PAYLOAD_CHANGED_BY_AUDIT")
    snapshot_hash=sha(json.dumps(before,ensure_ascii=True,sort_keys=True,separators=(",",":")).encode())
    report={"product":PRODUCT,"build_gate":BUILD_GATE,"notice_checker":LIC_CODE,
            "payload_runtime_tree_sha256":snapshot_hash,"wheelhouse_sha256":WHEELS_SHA,
            "install_only_sha256":INSTALL_SHA,"full_declaration_source_sha256":FULL_SHA,
            "installed_wheels":installed_wheels,"extra_dist_info":extras,"archived_wheels":wheel_report,
            "runtime_declarations":declaration,"candidate_runtime_notices":raw_material_report,
            "upstream_full_notices":full_material_report,"declared_at_same_candidate_path":declared_at_candidate_path,
            "declared_exact_bytes_at_any_candidate_path":declared_exact_bytes_any_path,
            "embedded_candidate_wheels":embedded,"separate_source_only_supplement":exact_supplement,
            "release_permission_or_completeness_confirmed":False}
    statuses=[notice["status"] for item in installed_wheels.values() for notice in item["installed_notice_evidence"]]
    gaps={
        "no_embedded_wheel_notice":sorted(k for k,v in installed_wheels.items() if not v["wheel_embedded_files"]),
        "wheel_declared_missing_count":sum(sum(s.startswith("missing:") for s in v["wheel_issues"])
                                           for v in installed_wheels.values()),
        "wheel_label_manual_review_count":sum(any(s.startswith("inspect_freeform_") or s in
                                                 ("no_license_label","conflicting_license_headers") for s in v["wheel_issues"])
                                              for v in installed_wheels.values()),
        "wheel_notice_install_unmapped_or_differs":sum(s!="exact" for s in statuses),
        "native_extension_declaration_gap_count":sum(bool(x["unverified"]) for x in declaration["linked_library_declarations"]),
        "full_declared_material_gap_count":len(full_material_report["unverified"]),
        "declaration_text_not_matched_anywhere_in_candidate":len(declared_exact_bytes_any_path)-sum(declared_exact_bytes_any_path.values()),
        "unmatched_canonical_runtime_paths":len(declared_at_candidate_path)-sum(declared_at_candidate_path.values()),
    }
    counts={"archived_wheels":len(wheel_report),"identity_verified_preloaded_wheels":len(installed_wheels),
            "wheels_with_archive_notice":sum(bool(x["files"]) for x in wheel_report),
            "wheel_notice_files":len(statuses),"installed_exact_notice_files":statuses.count("exact"),
            "extra_installed_distributions":len(extras),
            "native_runtime_input_members_verified":len(installed),
            "candidate_native_notice_file_count":len(raw_material_report["files"]),
            "full_source_notice_file_count":len(full_material_report["files"]),
            "runtime_declared_file_paths":len(declared_at_candidate_path),
            "same_path_declared_notice_present_in_candidate":sum(declared_at_candidate_path.values()),
            "exact_declaration_text_at_any_candidate_path":sum(declared_exact_bytes_any_path.values()),
            "embedded_ensurepip_wheels":len(embedded),
            "embedded_wheel_notice_files":sum(len(x["files"]) for x in embedded),
            "native_extension_records":len(declaration["linked_library_declarations"])}
    metadata=sha(json.dumps(report,sort_keys=True,separators=(",",":"),ensure_ascii=True).encode())
    print("CANDIDATE_NOTICE_EVIDENCE",json.dumps({"counts":counts,"gaps":gaps,
          "runtime_tree_sha256":snapshot_hash,"inventory_sha256":metadata},sort_keys=True),flush=True)
    print("FAST_MCP_SLIM_NOTICE_SCOPE wheel_text_absent=1 installed_text_absent=1 "
          "pinned_source_notice_separate=1 wheel_build_provenance_unverified=1",flush=True)
    print("STATIC_NOTICE_SCOPE no_raw_output=1 app_or_native_vendored_obligations_not_cleared=1 "
          "release_approval=0 uploaded=0 original_artifact_read=0",flush=True)


if __name__=="__main__":
    os.umask(0o077)
    try:
        operation=sys.argv[1]
        args=tuple(Path(s).resolve(strict=True) for s in sys.argv[2:])
        {"fetch-full":fetch_full,"audit":audit_payload}[operation](*args)
    except Exception as error:
        import traceback
        row=traceback.extract_tb(error.__traceback__)[-1]
        text=str(error)
        reason=text if type(error) is RuntimeError and text.isupper() and len(text)<128 else type(error).__name__
        print("NOTICE_AUDIT_STOP",reason,row.name,row.lineno,flush=True)
        raise SystemExit(1) from None
