"""Let PhoneDive answer the WireGuard app itself (SideStore's em_proxy), so it needs no VPN extension.

Run from PhoneDive's ios folder, before xcodegen. Expects .build/emproxy/emproxy.o.
"""
from pathlib import Path


def change(path, before, after):
    p = Path(path)
    s = p.read_text(encoding="utf-8")
    assert s.count(before) == 1, f"{path}: expected 1 match, found {s.count(before)}"
    p.write_text(s.replace(before, after), encoding="utf-8")


assert Path(".build/emproxy/emproxy.o").is_file(), "emproxy.o is missing"

header = Path("PhoneDiveApp/PhoneDiveBridge.h")
header.write_text(header.read_text(encoding="utf-8") + """
// em_proxy (SideStore, AGPL-3.0): a WireGuard server on this iPhone that returns 10.7.0.1 to it.
int start_emotional_damage(const char *bind_addr);
int stop_emotional_damage(void);
""", encoding="utf-8")

change("project.yml",
       "        SWIFT_OBJC_BRIDGING_HEADER: PhoneDiveApp/PhoneDiveBridge.h\n",
       "        SWIFT_OBJC_BRIDGING_HEADER: PhoneDiveApp/PhoneDiveBridge.h\n"
       "        OTHER_LDFLAGS: \"$(inherited) $(PROJECT_DIR)/.build/emproxy/emproxy.o\"\n")

change("PhoneDiveApp/PhoneController.swift",
       "            shared = await UserVPNLoopbackProbe.returns()\n",
       """            _ = start_emotional_damage("127.0.0.1:51820")
            // The WireGuard app repeats its handshake every 5 seconds, so give it time to find the server.
            for attempt in 0..<10 {
                shared = await UserVPNLoopbackProbe.returns()
                if shared || Task.isCancelled { break }
                if attempt == 0 {
                    // iOS can kill the server's socket while the app sleeps. Open a new one.
                    _ = stop_emotional_damage()
                    _ = start_emotional_damage("127.0.0.1:51820")
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
""")
print("em_proxy added")
