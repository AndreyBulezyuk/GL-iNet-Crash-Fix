# GL-iNet-Crash-Fix
GL iNet Travel Routers have a few known issues, which are easy to fix by the Company. But they don't. 
- First Issue: they advertise heavily with VPN + AdGuard + many other Services. In practice, just running AdGuard DNS alone, with a few Blocklists, will crash your router due to limited RAM.
- Second Issue: MicroSD Card Slot returns IO Error. Making it virutally useless. Downgrading to another firmware could fix this Error, but might introduce Security risks. 

So here is a small fix to increase the available RAM of your GL iNet Travel Router, by extending it with zram and SWAP storage on external USB Stick (or microSD Card, in case your port works).

The whole Script was coded by Claude Code, tested on a real productive Router GL.iNet GL-AXT1800. (tested on 31.12.2026)

![Screen1](screen1.png)
