# Securius Hub

Install Securius Hub on your dedicated device using the command below:

```bash
curl -fsSL https://raw.githubusercontent.com/securius-core/securius-hub-install/main/install.sh | bash
```

## Network details

The device needs a network cable to your router.

Before installing, check these against your network for conflicts.

**LAN IPs:** claimed automatically from the final-octet range **`.50`-`.99`** of
your home network. Keep your router's DHCP pool clear of that range to avoid conflicts.

**Ports:**

| Port | Proto | App |
|------|-------|-----|
| `48080` | tcp | Hub |
| `48081` | tcp | Shield |
| `48082`+ | tcp | Future products |
