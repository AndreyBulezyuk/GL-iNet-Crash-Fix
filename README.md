# GL-iNet-Crash-Fix
GL iNet Travel Routers have a few known issues, which are easy to fix by the Company. But they don't. 
- First Issue: they advertise heavily with VPN + AdGuard + many other Services. In practice, just running AdGuard DNS alone, with a few Blocklists, will crash your router due to limited RAM.
- Second Issue: MicroSD Card Slot returns IO Error. Making it virutally useless. Downgrading to another firmware could fix this Error, but might introduce Security risks. 

So here is a small fix to increase the available RAM of your GL iNet Travel Router, by extending it with zram and SWAP storage on external USB Stick (or microSD Card, in case your port works).

⚠️ ! The whole Script was coded by Claude Code, tested on a real productive Router GL.iNet GL-AXT1800. (tested on 31.12.2026). ⚠️
⚠️ Use at your own risk ! ⚠️

# Quickstart
1. Plug a USB stick (4 GB or more) into the router. **It will be erased in step 5.**
2. Log in: `ssh root@192.168.8.1` (password = your GL.iNet admin password)
3. Download: `wget -O /tmp/fix.sh https://raw.githubusercontent.com/AndreyBulezyuk/GL-iNet-Crash-Fix/main/fix.sh`
4. Check your router (makes no changes): `sh /tmp/fix.sh`
5. Erase and prepare the stick: `sh /tmp/fix.sh format`
6. Install: `sh /tmp/fix.sh install`
7. Restart: `reboot`

Never unplug the stick while the router is on. Undo: `sh /tmp/fix.sh uninstall`, then `reboot`.
`/tmp` is cleared on reboot, so repeat step 3 before running the script again.

![Screen1](screen1.png)
