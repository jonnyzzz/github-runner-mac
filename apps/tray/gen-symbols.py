#!/usr/bin/env python3
"""Regenerates the ffi.symbols list in package.blood from main.blood (run after adding a
selector, class or callback there). The rest of package.blood is left as it is."""
import pathlib, re
here = pathlib.Path(__file__).parent
src = (here / "main.blood").read_text()
syms = []
for pat in [r'@objc\("([^"]+)"\)', r'@objc_class\("([^"]+)"\)', r'@c_symbol\("([^"]+)"\)',
            r'@c_fn\("([^"]+)"\)', r'=\s*"([A-Za-z_][A-Za-z0-9_]*)"\s*$']:
    for m in re.findall(pat, src, re.M):
        if m not in syms:
            syms.append(m)
body = ",\n".join(f'            "{s}"' for s in syms)
pkg = here / "package.blood"
text = pkg.read_text()
new, n = re.subn(r'(        symbols: \[\n).*?(\n        \])', lambda m: m.group(1) + body + m.group(2), text, flags=re.S)
assert n == 1, "symbols list not found in package.blood"
pkg.write_text(new)
print(f"{len(syms)} symbols")
