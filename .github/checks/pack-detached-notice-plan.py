"""Offline detached notice-material evidence for existing Pack 69befa7; no delivery or approval."""
import hashlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import sys
import tarfile
import tempfile
from urllib.parse import unquote, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

PRODUCT="69befa75e3c11c9c2a277ed58888249969b4486d"
PRODUCT_TREE="9bd3b17dd42923838131e91d4b2f063c935a4f9d"
BUILD_GATE="c98da32071b6c3c546c8215aa32e014a35469334"
BUILD_RUN=50569993844
BUILD_JOB=156039462668
ZIP_REFERENCE="3edf038874649677788540b78cf2dbe83e7c12819cbab86a59d0344524b77701"
STAGED_RUNTIME_REFERENCE="cb916cd0398b6b7b7f39dea3a11a61c93c2a63c5a27fa708a79628965372e9f6"
INSTALL_SHA="8f49cf65aeaf5f9e412ba809c8fd298bdd062e51995dcbe68fc566d70495ead4"
FULL_SHA="048c169011966390a1532ff083434b22a8e2fbbf8d70d8a315f4ed1b65152ba2"
PIN_MANIFEST_SHA="0432259ba4796099b2726b51b02b66fcec631bbadc7f8f976daebf33ea88ca49"
LOCK_SHA="65cb47735454bb757e1fe0f9e60e526b4cbb67a2813ec1622e11410c2eb3032f"
BASE_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-aarch64-apple-darwin-"
CDN={"release-assets.githubusercontent.com","objects.githubusercontent.com"}
SLIM_FILE="fastmcp_slim-4.1.8-py3-none-any.whl"
SCHEMA="pack-detached-notice-evidence-v1"
LIMIT=256*1024


def require(cond,reason):
    if not cond:
        raise ValueError(reason)


def digest(blob):
    return hashlib.sha256(blob).hexdigest()


def canonical(obj):
    return (json.dumps(obj,sort_keys=True,separators=(",",":"),ensure_ascii=True)+"\n").encode("ascii")


def load_pins(gate):
    path=gate/".github/checks/pack-wheel-sources-arm64-cp312.json"
    raw=path.read_bytes()
    require(digest(raw)==PIN_MANIFEST_SHA,"PIN_MANIFEST")
    pins=json.loads(raw)
    require(digest(pins["lock"].encode("ascii"))==LOCK_SHA and len(pins["wheels"])==62,"LOCK_IDENTITY")
    rows=[r for r in pins["wheels"] if r[0]==SLIM_FILE]
    require(len(rows)==1 and rows[0][1:3]==["fastmcp-slim","4.1.8"],"SLIM_PIN")
    return pins,rows[0]


class AssetRedirect(HTTPRedirectHandler):
    def __init__(self,astral):
        self.astral=astral
    def redirect_request(self,req,fp,code,msg,headers,url):
        dst=urlsplit(url)
        require(self.astral and dst.scheme=="https" and dst.netloc in CDN and not dst.fragment,"REDIRECT_REFUSED")
        return super().redirect_request(req,fp,code,msg,headers,url)


def fetch_one(url,cap,sha,astral,exact=None):
    endpoint=urlsplit(url)
    if astral:
        require(url.startswith(BASE_URL) and endpoint.netloc=="github.com","ASTRAL_ORIGIN")
    else:
        require(endpoint.scheme=="https" and endpoint.netloc=="files.pythonhosted.org" and
                endpoint.path.startswith("/packages/") and not (endpoint.query or endpoint.fragment) and
                unquote(endpoint.path.rsplit("/",1)[-1])==SLIM_FILE,"WHEEL_ORIGIN")
    client=build_opener(AssetRedirect(astral))
    with client.open(Request(url,headers={"Accept-Encoding":"identity","User-Agent":"Pack-detached-notice-evidence/1"}),
                     timeout=100) as stream:
        end=urlsplit(stream.url)
        require(stream.status==200 and (stream.url==url or astral and end.scheme=="https" and end.netloc in CDN)
                and stream.headers.get("Content-Encoding","identity")=="identity","INPUT_TRANSPORT")
        data=stream.read(cap+1)
    require(0<len(data)<=cap and digest(data)==sha and (exact is None or len(data)==exact),"RELEASE_INPUT_HASH")
    return data


def acquire(work,gate):
    _,item=load_pins(gate)
    size,checksum,url=item[3:]
    tuples=[
        ("install.tar.gz",BASE_URL+"install_only.tar.gz",32*1024**2,INSTALL_SHA,True,None),
        ("full.tar.zst",BASE_URL+"pgo%2Blto-full.tar.zst",64*1024**2,FULL_SHA,True,None),
        (SLIM_FILE,url,size,checksum,False,size),
    ]
    for filename,src,cap,want,astral,exact in tuples:
        data=fetch_one(src,cap,want,astral,exact)
        with (work/filename).open("xb") as out:
            out.write(data)
        (work/filename).chmod(0o400)
    print("PINNED_NOTICE_SOURCE_BYTES_PASS astral=2 fastmcp_slim_wheel=1 original_actions_zip=0",flush=True)


def selected_tar(raw,mode,pin):
    # Independent second pass reads only the required regular members from the
    # separately digest-pinned archive, never an archive extraction.
    out={}
    with tarfile.open(fileobj=io.BytesIO(raw),mode=mode) as src:
        for item in src:
            if item.name not in pin:
                continue
            require(item.name not in out and item.isreg() and 0<item.size<=LIMIT,"AMBIGUOUS_SOURCE_MEMBER")
            data=src.extractfile(item).read()
            require(len(data)==item.size,"SOURCE_MEMBER_SIZE")
            out[item.name]=data
    require(set(out)==pin,"SOURCE_MEMBER_SET")
    return out


def source_plan(work,gate,licensed):
    sys.path.insert(0,str(licensed/"installer"))
    import trial_license_inventory as lic
    from email.parser import BytesHeaderParser
    from email import policy
    pins,slim_pin=load_pins(gate)
    install=(work/"install.tar.gz").read_bytes()
    full=(work/"full.tar.zst").read_bytes()
    slim=(work/SLIM_FILE).read_bytes()
    require(digest(install)==INSTALL_SHA and digest(full)==FULL_SHA and
            digest(slim)==slim_pin[4] and len(slim)==slim_pin[3],"AUDIT_INPUT_HASH")
    installed,_,_,_=lic.scan(install,False)
    available,materials,_,metadata=lic.scan(full,True)
    declarations,paths=lic.runtime_info(metadata,installed,available,materials)
    require(len(installed)==1762 and len(declarations["linked_library_declarations"])==15 and
            len(paths)==14 and all(p in materials and materials[p].strip() for p in paths),"DECLARED_NOTICE_SCOPE")
    actual=selected_tar(full,"r|zst",{"python/"+p for p in paths})
    require(all(actual["python/"+p]==materials[p] for p in paths),"INDEPENDENT_NOTICE_READER_MISMATCH")
    rows,bytes_for_sidecar=[],{}
    for index,p in enumerate(sorted(paths),start=1):
        key=f"astral-{index:02}.txt"
        blob=actual["python/"+p]
        rows.append({"path":"notices/"+key,"kind":"astral-full-source-declaration",
                     "source_member":"python/"+p,"sha256":digest(blob)})
        bytes_for_sidecar[key]=blob
    archived=lic.wheel(SLIM_FILE,slim,{})
    supplement,raw=lic.slim.supplement([archived])
    require(supplement["embedded_in_wheel"] is False and supplement["build_provenance_verified"] is False
            and not archived["files"] and digest(raw)==supplement["sha256"],"FAST_MCP_SOURCE_DISTINCTION")
    key="fastmcp-slim-source-only.txt"
    rows.append({"path":"notices/"+key,"kind":"fastmcp-upstream-source-only",
                 "source_member":"PrefectHQ/fastmcp@7c4cd488dc4d3e80bb53c613c3aecd66dc7a37d4:LICENSE",
                 "sha256":digest(raw)})
    bytes_for_sidecar[key]=raw

    # Identify the previously observed extra only from exact metadata bytes
    # inside the pinned install archive, whose native records matched the
    # current staged runtime in the earlier regression. No module is imported.
    leafs={p for p in installed if re.fullmatch(r"lib/python3\.12/site-packages/[^/]+\.dist-info/METADATA",p)}
    actual_meta=selected_tar(install,"r|gz",{"python/"+p for p in leafs})
    locked={lic.canonical(row[1]) for row in pins["wheels"]}
    base_dist=[]
    for p in sorted(leafs):
        blob=actual_meta["python/"+p]
        require(digest(blob)==installed[p][2],"BASE_METADATA_CHANGED")
        head=BytesHeaderParser(policy=policy.default).parsebytes(blob)
        require(len(head.get_all("Name",[]))==len(head.get_all("Version",[]))==1,"BASE_METADATA_IDENTITY")
        name=lic.canonical(head["Name"])
        version=str(head["Version"])
        require(re.fullmatch("[a-z0-9-]+",name) and re.fullmatch("[a-zA-Z0-9_.+-]+",version),"UNSAFE_METADATA")
        if name not in locked:
            base_dist.append({"name":name,"version":version,"metadata_sha256":digest(blob)})
    require(len(base_dist)==1,"BASE_EXTRA_COUNT_NOT_CONFIRMED")
    return rows,bytes_for_sidecar,base_dist


def verify_sidecar(directory,expected,guards):
    read_fd=guards["read_fd"]
    decode=guards["pairs_without_duplicates"]
    directory_fd=os.open(directory,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:
        require(set(os.listdir(directory_fd))=={"manifest.json","notices"},"SIDECAR_TOPLEVEL")
        parsed=json.loads(read_fd("manifest.json",in_directory=directory_fd,limit=LIMIT).decode("ascii"),
                          object_pairs_hook=decode)
        require(parsed==expected,"SIDECAR_MANIFEST_DIFFERS_FROM_TRUSTED_PLAN")
        names={r["path"].removeprefix("notices/"):r["sha256"] for r in expected["notices"]}
        require(len(names)==15 and all(guards["NAME"].fullmatch(n) for n in names),"SIDECAR_PLAN_PATHS")
        d=os.open("notices",os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=directory_fd)
        try:
            require(set(os.listdir(d))==set(names),"SIDECAR_NAME_SET")
            for name,checksum in names.items():
                require(read_fd(name,in_directory=d,limit=LIMIT,take_digest=True)==checksum,"SIDECAR_NOTICE_DIFFERS")
        finally:
            os.close(d)
    finally:
        os.close(directory_fd)


def proof(work,gate,licensed,syn):
    guards=runpy.run_path(str(syn/"installer/test_synthetic_notice_envelope.py"))
    rows,blobs,extra=source_plan(work,gate,licensed)
    manifest={"schema":SCHEMA,"product":PRODUCT,"product_tree":PRODUCT_TREE,
              "prior_candidate":{"gate":BUILD_GATE,"run":BUILD_RUN,"job":BUILD_JOB,
                                 "zip_sha256":ZIP_REFERENCE,"opaque_zip_reopened":False,
                                 "previous_runtime_tree_sha256":STAGED_RUNTIME_REFERENCE},
              "source_inputs":{"astral_install_only_sha256":INSTALL_SHA,"astral_full_sha256":FULL_SHA,
                               "official_source_pin_sha256":PIN_MANIFEST_SHA},
              "notices":rows,"distribution_approved":False}
    body=canonical(manifest)
    with tempfile.TemporaryDirectory(prefix="notice-sidecar-",dir=work) as td:
        root=Path(td)/"sidecar"
        notice=root/"notices"
        notice.mkdir(parents=True)
        entry=root/"manifest.json"
        entry.write_bytes(body)
        for filename,blob in blobs.items():
            (notice/filename).write_bytes(blob)
        verify_sidecar(root,manifest,guards)

        def rejected(tag):
            try:
                verify_sidecar(root,manifest,guards)
            except (ValueError,OSError):
                return
            raise ValueError(tag)
        first=notice/"astral-01.txt"
        base=first.read_bytes()
        first.write_bytes(base+b"\ninert tail for rejection of altered proof\n")
        rejected("NOTICE_MUTATION_ACCEPTED")
        first.write_bytes(base)
        via=json.loads(body)
        via["notices"][-1]["kind"]="wheel-embedded"
        entry.write_bytes(canonical(via))
        rejected("SOURCE_MISATTRIBUTION_ACCEPTED")
        via=json.loads(body)
        via["prior_candidate"]["zip_sha256"]="0"*64
        entry.write_bytes(canonical(via))
        rejected("CANDIDATE_REFERENCE_REBIND_ACCEPTED")
        via=json.loads(body)
        via["notices"].append(via["notices"][0].copy())
        entry.write_bytes(canonical(via))
        rejected("DUPLICATE_NOTICE_ACCEPTED")
        entry.write_bytes(body)
        first.unlink()
        target=Path(td)/"same-notice-bytes"
        target.write_bytes(base)
        first.symlink_to(target)
        rejected("SYMLINK_NOTICE_ACCEPTED")
        first.unlink()
        first.write_bytes(base)
        verify_sidecar(root,manifest,guards)

    require(not Path(td).exists(),"EPHEMERAL_SIDECAR_NOT_REMOVED")
    # Approved output is only source member names, cryptographic digests and
    # scope; no notice content/text, personal/path data or deliverable attachment.
    print("DETACHED_NOTICE_EVIDENCE",json.dumps({"sidecar_manifest_sha256":digest(body),
            "independent_source_plan_sha256":digest(canonical(rows)),
            "astral_source_paths":14,"fastmcp_source_only":1,"source_paths_and_digests":rows,
            "extra_base_install_distribution":extra,"previous_zip_reference_only":ZIP_REFERENCE,
            "actual_zip_reopened":False,"mutations_rejected":5,"notice_content_uploaded":False,
            "distribution_approved":False},sort_keys=True),flush=True)


if __name__=="__main__":
    os.umask(0o077)
    try:
        name=sys.argv[1]
        args=tuple(Path(p).resolve(strict=True) for p in sys.argv[2:])
        {"fetch":acquire,"proof":proof}[name](*args)
    except Exception as exc:
        import traceback
        frame=traceback.extract_tb(exc.__traceback__)[-1]
        text=str(exc)
        label=text if type(exc) is ValueError and text.isupper() and len(text)<120 else type(exc).__name__
        print("DETACHED_NOTICE_STOP",label,frame.name,frame.lineno,flush=True)
        raise SystemExit(1) from None
