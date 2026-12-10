# PPTP connections

In **Proxies → Add → PPTP**, enter the server, port (1723 unless specified), username and password. Enable the PPTP system helper on first use. If macOS asks for approval, open System Settings from the connection form and allow Lumen under Login Items & Extensions. Use **Check connection** before saving. Once saved, select the connection as a profile's or virtual machine's network exit.

PPTP is intended for compatibility with older servers. Lumen uses MS-CHAPv2 and 128-bit MPPE by default. Only enable the unencrypted mode for a server that requires it. PPTP requires IPv4 and GRE (IP protocol 47) in addition to the TCP control connection. An intervening firewall or NAT needs to support PPTP.

The signed system helper opens a GRE socket to the selected server. PPP and password handling run in the app's sandboxed tunnel subprocess. The selected window or VM receives a unique authenticated relay, and its traffic stops if the tunnel drops. Only the PPP link's negotiated IPv4 and DNS settings are used by the tunnel.

The signed direct-distribution app includes support when built with `PPTP=1` (the default when `OVPN=1`). Run `python3 scripts/check_pptp_tunnel.py .build/debug/LumenTunnel` after building the worker to test PPP authentication, encrypted traffic, DNS, and link loss with a scripted peer.
