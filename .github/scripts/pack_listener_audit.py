"""Static tests and a fail-closed parser for macOS lsof -nP -iTCP:8794 -sTCP:LISTEN -Fpn."""
import re
import subprocess
import unittest


ADDRESS = b"n127.0.0.1:8794"


class AuditError(RuntimeError):
    pass


def parse(status, raw, diagnostic, expected, label=None):
    # Count separators before trimming; never expose raw rows, stderr, names or PIDs.
    body = raw.rstrip(b"\n")
    rows = body.split(b"\n") if body else []
    pid_rows = [r[1:] for r in rows if r.startswith(b"p")]
    owners = {int(p) for p in pid_rows if re.fullmatch(rb"[1-9][0-9]{0,9}", p)}
    names = [r for r in rows if r.startswith(b"n")]
    fds = [i for i, row in enumerate(rows) if re.fullmatch(rb"f[0-9]{1,10}", row)]
    unknown = len(rows) - len(pid_rows) - len(names) - len(fds)
    tags = "".join(chr(r[0]) if r and r[0:1].isalpha() else "?" for r in rows[:10])
    if label is not None:
        print("LSOF_SHAPE", label, "rc", status, "p", len(pid_rows), "unique", len(owners),
              "n", len(names), "exact", names.count(ADDRESS), "unknown", unknown,
              "tags", tags or "-", "fd", len(fds), "blank", rows.count(b""),
              "listen_state", rows.count(b"TST=LISTEN"), "terminal_lf", len(raw) - len(body), "stderr", int(bool(diagnostic)),
              "owner_match", int(expected is not None and owners == {expected}), flush=True)
    if diagnostic:
        raise AuditError("LSOF_DIAGNOSTIC")
    if expected is None:
        if status != 1 or raw:
            raise AuditError("PORT_NOT_PROVEN_CLEAR")
        return
    if status != 0:
        raise AuditError("LSOF_QUERY_FAILED")
    if unknown or not rows or not rows[0].startswith(b"p"):
        raise AuditError("UNEXPECTED_OR_UNOWNED_FIELD")
    if fds and (len(fds) != 1 or rows[fds[0]+1:fds[0]+2] != [ADDRESS]):
        raise AuditError("UNEXPECTED_DESCRIPTOR_FIELD")
    if any(not re.fullmatch(rb"[1-9][0-9]{0,9}", p) for p in pid_rows):
        raise AuditError("INVALID_PID_FIELD")
    if owners != {expected}:
        raise AuditError("UNEXPECTED_LISTENER_OWNER")
    # Repeated PID tags are fine, multiple socket records are not.
    if names != [ADDRESS]:
        raise AuditError("NOT_ONE_EXACT_LOOPBACK_LISTENER")


def audit(label, expected=None):
    query = subprocess.run(["/usr/sbin/lsof", "-nP", "-iTCP:8794", "-sTCP:LISTEN", "-Fpn"],
                           capture_output=True, timeout=10)
    parse(query.returncode, query.stdout, query.stderr, expected, label)


class ListenerTests(unittest.TestCase):
    def test_only_exact_address(self):
        for address in (b"0.0.0.0:8794", b"*:8794", b"127.0.0.1:8795", b"[::1]:8794",
                        b"127.0.0.1:8794 ", b"127.0.0.1:8794\nn127.0.0.1:8794"):
            with self.subTest(address=address), self.assertRaises(AuditError):
                parse(0, b"p71\nn" + address, b"", 71)

    def test_extra_or_different_owner(self):
        for rows in (b"p71\np72\n" + ADDRESS, b"p71\n" + ADDRESS + b"\np72", b"p72\n" + ADDRESS):
            with self.assertRaisesRegex(AuditError, "UNEXPECTED_LISTENER_OWNER"):
                parse(0, rows, b"", 71)

    def test_one_owner_and_terminal_separators(self):
        for rows in (b"p71\n" + ADDRESS, b"p71\np71\n" + ADDRESS + b"\n\n",
                     b"p71\n" + ADDRESS + b"\np71\n"):
            parse(0, rows, b"", 71)

    def test_descriptor_must_be_unique_numeric_and_precede_its_name(self):
        parse(0, b"p71\nf1\n" + ADDRESS + b"\n", b"", 71)
        for rows in (b"p71\nf1\nf2\n" + ADDRESS, b"p71\nfERR\n" + ADDRESS,
                     b"p71\n" + ADDRESS + b"\nf1"):
            with self.assertRaises(AuditError):
                parse(0, rows, b"", 71)

    def test_malformed_or_unowned(self):
        for rows in (b"", ADDRESS, ADDRESS + b"\np71", b"p71\n\n" + ADDRESS, b"p71\nx1\n" + ADDRESS,
                     b"p71\np\n" + ADDRESS, b"p71\np71x\n" + ADDRESS, b"p71\n"):
            with self.assertRaises(AuditError):
                parse(0, rows, b"", 71)

    def test_query_errors_cannot_prove_clear_or_owned(self):
        parse(1, b"", b"", None)
        for status, raw, diagnostic in ((0, b"", b""), (2, b"", b""), (1, b"", b"warning"),
                                        (1, b"\n", b""), (0, b"p71\n" + ADDRESS, b"")):
            with self.assertRaises(AuditError):
                parse(status, raw, diagnostic, None)
        for status, diagnostic in ((1, b""), (0, b"warning")):
            with self.assertRaises(AuditError):
                parse(status, b"p71\n" + ADDRESS, diagnostic, 71)


if __name__ == "__main__":
    unittest.main(verbosity=2)
