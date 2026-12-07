#!/usr/bin/env python3
"""Минимальная замена dig для проверок на машине без bind-tools (использует dnspython).

Поддерживает только то, что нужно скриптам комплекта и tests/local-test.sh:
  dig [+short] [+noall] [+comments] [+answer] [+time=N] [+tries=N] [+tcp|+notcp] [+ignore] [-p PORT] [@SERVER] NAME [TYPE]
  dig -x ADDRESS ...
На VM используется настоящий dig из пакета bind-tools; этот файл в архив комплекта
попадает только как тестовый инструмент.
"""
import sys
import dns.exception
import dns.flags
import dns.message
import dns.query
import dns.rcode
import dns.reversename


def main(argv):
    short = False
    comments = False
    answer = False
    timeout = 5.0
    tries = 3
    tcp = False
    ignore_truncation = False
    port = 53
    server = "127.0.0.1"
    name = None
    rtype = "A"
    reverse = None
    args = argv[:]
    i = 0
    while i < len(args):
        a = args[i]
        if a == "+short":
            short = True
        elif a == "+comments":
            comments = True
        elif a.startswith("+time="):
            timeout = float(a.split("=", 1)[1])
        elif a.startswith("+tries="):
            tries = int(a.split("=", 1)[1])
        elif a == "+tcp":
            tcp = True
        elif a == "+notcp":
            tcp = False
        elif a == "+ignore":
            ignore_truncation = True
        elif a == "+answer":
            answer = True
        elif a in ("+noall", "+nocomments", "+nostats", "+noedns"):
            pass
        elif a == "-p":
            if i + 1 >= len(args):
                print("missing value for -p", file=sys.stderr)
                return 2
            i += 1
            port = int(args[i])
        elif a == "-x":
            if i + 1 >= len(args):
                print("missing value for -x", file=sys.stderr)
                return 2
            i += 1
            reverse = args[i]
        elif a.startswith("@"):
            server = a[1:]
        elif a.startswith("+") or a.startswith("-"):
            pass
        elif name is None and reverse is None:
            name = a
        else:
            rtype = a
        i += 1
    if reverse:
        name = dns.reversename.from_address(reverse).to_text()
        rtype = "PTR"
    if not name:
        print("usage: dig-shim [@server] name [type]", file=sys.stderr)
        return 1
    q = dns.message.make_query(name, rtype)
    resp = None
    for _ in range(max(tries, 1)):
        try:
            resp = dns.query.tcp(q, server, timeout=timeout, port=port) if tcp else dns.query.udp(q, server, timeout=timeout, port=port)
            if resp.flags & dns.flags.TC and not tcp and not ignore_truncation:
                resp = dns.query.tcp(q, server, timeout=timeout, port=port)
            break
        except (dns.exception.Timeout, OSError):
            continue
    if resp is None:
        print(";; communications error: timed out; no servers could be reached", file=sys.stderr)
        return 9
    if short:
        for rrset in resp.answer:
            for rr in rrset:
                print(rr.to_text())
        return 0
    if comments:
        print(";; ->>HEADER<<- opcode: QUERY, status: %s, id: %d" % (dns.rcode.to_text(resp.rcode()), resp.id))
        print(f";; flags: {dns.flags.to_text(resp.flags).lower()};")
        if answer and resp.answer:
            print(";; ANSWER SECTION:")
            for rrset in resp.answer:
                print(rrset.to_text())
        return 0
    if answer:
        for rrset in resp.answer:
            print(rrset.to_text())
        return 0
    print(resp.to_text())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
